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
#include "rhino/interactive/scene/rulers.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/geometry.hpp"
#include "rhino/values/identities.h"

namespace rhino::interactive::scene {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto stroke_of(std::unique_ptr<ON_Curve> curve, decltype(Stroke::heads) heads, bool inked = false) -> std::vector<Stroke> {
    const auto traced = [&] {
        const bool closed = curve->IsClosed();
        std::vector<Stroke> strokes;
        strokes.push_back(Stroke{.curve = std::move(curve), .heads = closed ? decltype(heads){} : heads, .inked = inked});
        return strokes;
    };
    return curve ? traced() : std::vector<Stroke>{};
}

// --- [SERVICES] ------------------------------------------------------------------------

class Shape_source final : public CRhinoWidgetGeometry {
public:
    auto AddToDrawCache(IRhWidgetDrawCache&, const ON_Xform&, const UUID&) -> bool override { return false; }
};

class Recorder final : public IRhWidgetDrawCacheEx3 {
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

    explicit Recorder(const ON_Xform& unit)
        : unit_{unit} {}

    auto AddArc(const ON_Arc& arc, const UUID&) -> void override { add(std::make_unique<ON_ArcCurve>(arc), ON_Arrowhead::arrow_type::None); }

    auto AddCircle(const ON_Circle& circle, const UUID&) -> void override { add(std::make_unique<ON_ArcCurve>(circle), ON_Arrowhead::arrow_type::None); }

    auto AddEllipse(const ON_Ellipse& ellipse, const UUID&) -> void override {
        auto curve = std::make_unique<ON_NurbsCurve>();
        add(ellipse.GetNurbForm(*curve) != 0 ? std::move(curve) : nullptr, ON_Arrowhead::arrow_type::None);
    }

    auto AddLine(const ON_3dPoint& from, const ON_3dPoint& to, const UUID&) -> void override { add(std::make_unique<ON_LineCurve>(from, to), ON_Arrowhead::arrow_type::None); }

    auto AddArrow(const ON_3dPoint& from, const ON_3dPoint& to, const UUID&) -> void override { add(std::make_unique<ON_LineCurve>(from, to), ON_Arrowhead::DefaultArrowType()); }

    auto AddDottedLine(const ON_3dPoint& from, const ON_3dPoint& to, const UUID&) -> void override { add(std::make_unique<ON_LineCurve>(from, to), ON_Arrowhead::arrow_type::None); }

    auto AddClippingPlane(ON_3dPoint corner_a, ON_3dPoint corner_b, ON_3dPoint corner_c, ON_3dPoint corner_d, const UUID&) -> void override {
        ON_3dPointArray corners;
        add(values::assign_range(corners, std::array{corner_a, corner_b, corner_c, corner_d, corner_a}) ? std::make_unique<ON_PolylineCurve>(corners) : nullptr, ON_Arrowhead::arrow_type::None);
    }

    auto take() && -> std::vector<Stroke> { return std::move(strokes_); }

private:
    auto add(std::unique_ptr<ON_Curve> curve, ON_Arrowhead::arrow_type head) -> void {
        std::unique_ptr<ON_Curve> placed = !curve || unit_.IsSimilarity() != 0 ? std::move(curve) : std::unique_ptr<ON_Curve>{curve->NurbsCurve()};
        strokes_.append_range(
            stroke_of(placed && placed->Transform(unit_) ? std::move(placed) : nullptr, {ON_Arrowhead::arrow_type::None, head}, !ON_Color{attribute_.m_col}.IsUnset()) | std::views::as_rvalue);
    }

    ON_Xform unit_;
    std::vector<Stroke> strokes_;

public:
    // --- [IGNORED]

    auto SetInterestObject(const UUID&) -> void override {}

    auto SnapTo(const CRhinoSnapContext&, CRhinoSnapEvent&, const ON_Xform&) const -> bool override { return false; }

    auto EVF(const wchar_t*, void*) -> void* override { return nullptr; }

    auto AddObject(CRhWidgetGeometryCustomObjectRef&, const UUID&) -> void override {}

    auto AddText(const wchar_t*, const ON_Plane&, double, const ON_Font*, const ON_UUID&) -> void override {}

    auto AddTexture(const ON_Plane&, ON_Interval, ON_Interval, const ON_Texture&, const ON_UUID&, double) -> void override {}

    auto AddTexture(const ON_Sphere&, double, double, double, double, const ON_Texture&, const ON_UUID&, double) -> void override {}

    auto AddTexture(const ON_Cylinder&, double, double, const ON_Texture&, const ON_UUID&, double) -> void override {}

    auto AddTextureCap(const ON_Cylinder&, bool, const ON_Texture&, const ON_UUID&, double) -> void override {}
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
    const auto linear = [&] -> std::unique_ptr<ON_Curve> {
        const auto finish = [&] {
            points.Append(points[0]);
            return std::make_unique<ON_PolylineCurve>(points);
        };
        return !closed ? std::make_unique<ON_PolylineCurve>(points) : points.Reserve(static_cast<std::size_t>(count) + 1U) == nullptr ? nullptr : finish();
    };
    const auto nonlinear = [&] -> std::unique_ptr<ON_Curve> {
        const int usable_degree = std::clamp(degree, 1, count - 1);
        const auto control = [&] -> std::unique_ptr<ON_Curve> {
            auto curve = std::make_unique<ON_NurbsCurve>();
            const bool made = closed ? curve->CreatePeriodicUniformNurbs(3, usable_degree + 1, count, points.Array()) : curve->CreateClampedUniformNurbs(3, usable_degree + 1, count, points.Array());
            return made ? std::unique_ptr<ON_Curve>{std::move(curve)} : nullptr;
        };
        return magic_enum::enum_flags_test(flags, rhino_path_flags_interpolated) ? std::unique_ptr<ON_Curve>{RhinoInterpCurve(usable_degree, points, nullptr, nullptr, closed ? 3 : 0)} : control();
    };
    return count < 2 ? nullptr : degree <= 1 ? linear() : nonlinear();
}

auto heads_of(rhino_arrow_type start, rhino_arrow_type end) -> decltype(Stroke::heads) {
    return {ON_Arrowhead::ArrowTypeFromUnsigned(static_cast<unsigned int>(start)), ON_Arrowhead::ArrowTypeFromUnsigned(static_cast<unsigned int>(end))};
}

auto nurbs_of(const ON_Curve& curve) -> std::optional<ON_NurbsCurve> {
    ON_NurbsCurve converted;
    return curve.GetNurbForm(converted) != 0 ? std::optional{std::move(converted)} : std::nullopt;
}

// --- [FILLS]

auto gradient_of(const Reader& reader, rhino_range fill) -> std::optional<Primitive_cache::Gradient> {
    const std::span<const rhino_gradient> stated = slice(reader.rows().gradients, fill);
    const auto decoded = [&reader](const rhino_gradient& gradient) {
        return values::simple_array_of(slice(reader.rows().stops, gradient.stops),
            [&reader](const rhino_stop& stop) { return ON_ColorStop{color_at(reader, stop.color_components, stop.color), evaluate(reader, stop.position)}; })
            .transform([&](ON_SimpleArray<ON_ColorStop> stops) -> std::optional<Primitive_cache::Gradient> {
                const std::span colors{stops};
                const auto sorted = [&] {
                    std::ranges::stable_sort(colors, {}, &ON_ColorStop::m_position);
                    return std::optional{Primitive_cache::Gradient{
                        .type = static_cast<ON_GradientType>(gradient.type),
                        .stops = std::move(stops),
                        .from = place_of(reader, gradient.from),
                        .to = place_of(reader, gradient.to),
                        .repeat = evaluate(reader, gradient.repeat)
                    }};
                };
                return !colors.empty() && std::ranges::all_of(colors, [](const ON_ColorStop& stop) static { return ON_IsValid(stop.m_position); }) ? sorted() : std::nullopt;
            })
            .value_or(std::nullopt);
    };
    return stated.empty() ? std::nullopt : decoded(stated.front());
}

auto grade(decltype(Primitive_cache::fill) hatch, const std::optional<Primitive_cache::Gradient>& gradient) -> decltype(Primitive_cache::fill) {
    std::ranges::for_each(gradient, [&hatch](const Primitive_cache::Gradient& found) {
        hatch->SetGradientType(found.type);
        hatch->SetGradientColors(found.stops);
        hatch->SetGradientEndPoints(found.from, found.to);
        hatch->SetGradientRepeat(found.repeat);
    });
    return hatch;
}

auto fill_of(const std::optional<Primitive_cache::Gradient>& gradient, const ON_Plane& plane, std::span<const Stroke> loops) -> decltype(Primitive_cache::fill) {
    const ON_Xform local = ON_Xform::RotationTransformation(plane, ON_xy_plane);
    decltype(Primitive_cache::fill) hatch = std::make_unique<ON_Hatch>();
    hatch->SetPlane(plane);
    const bool complete = std::ranges::all_of(loops, [&](const Stroke& stroke) {
        std::unique_ptr<ON_Curve> flat{stroke.curve->DuplicateCurve()};
        const auto append = [&] {
            auto loop = std::make_unique<ON_HatchLoop>(flat.release(), hatch->LoopCount() == 0 ? ON_HatchLoop::ltOuter : ON_HatchLoop::ltInner);
            hatch->AddLoop(loop.release());
            return true;
        };
        return flat && flat->Transform(local) && flat->ChangeDimension(2) && append();
    });
    return complete && hatch->LoopCount() > 0 ? grade(std::move(hatch), gradient) : nullptr;
}

// --- [SHAPES]

auto normal_of(const rhino_shape& shape) noexcept -> CRhinoWidgetGeometry::eDrawNormal {
    const bool backward = magic_enum::enum_flags_test(shape.flags, rhino_shape_flags_normal_backward);
    return magic_enum::enum_flags_test(shape.flags, rhino_shape_flags_normal_forward) ? (backward ? CRhinoWidgetGeometry::dn_both : CRhinoWidgetGeometry::dn_forward)
                                                                                      : (backward ? CRhinoWidgetGeometry::dn_backward : CRhinoWidgetGeometry::dn_none);
}

struct Recording {
    std::reference_wrapper<Recorder> recorder;
    bool capped;
    CRhinoWidgetGeometry::eDrawNormal normal;
    const CRhinoWidgetGeometry::CSweep* _Nullable sweep;
};

struct Shape_row {
    auto (*record)(const Recording& to) -> void;
    rhino_shape_kind kind;
    eRhSnapGeom snaps;
};

constexpr std::array shape_rows{
    Shape_row{
        .record = [](const Recording& to) static { Shape_source{}.AddBoxToDrawCache(to.recorder, ON_Xform::IdentityTransformation, ON_nil_uuid); }, .kind = rhino_shape_kind_box, .snaps = sng_box
    },
    Shape_row{
        .record = [](const Recording& to) static { Shape_source{}.AddPlaneToDrawCache(to.recorder, ON_Xform::IdentityTransformation, ON_nil_uuid, to.capped, to.normal); },
        .kind = rhino_shape_kind_plane,
        .snaps = sng_plane_uvw
    },
    Shape_row{
        .record = [](const Recording& to) static { Shape_source{}.AddEllipsoidToDrawCache(to.recorder, ON_Xform::IdentityTransformation, ON_nil_uuid, to.sweep); },
        .kind = rhino_shape_kind_ellipsoid,
        .snaps = sng_sphere
    },
    Shape_row{
        .record = [](const Recording& to) static { Shape_source{}.AddCylinderToDrawCache(to.recorder, ON_Xform::IdentityTransformation, ON_nil_uuid, to.capped, to.sweep); },
        .kind = rhino_shape_kind_cylinder,
        .snaps = sng_cylinder
    }
};
static_assert(indexed(shape_rows, &Shape_row::kind));

auto record_shape(const rhino_shape& shape) -> std::vector<Stroke> {
    Recorder recorder{std::bit_cast<ON_Xform>(shape.unit)};
    CRhinoWidgetGeometry::CSweep sweep;
    sweep.angles = {.dHorzSweepSta = shape.sweep.horizontal.t0, .dHorzSweepEnd = shape.sweep.horizontal.t1, .dVertSweepSta = shape.sweep.vertical.t0, .dVertSweepEnd = shape.sweep.vertical.t1};
    sweep.iNumLat = shape.sweep.latitudes;
    sweep.iNumLon = shape.sweep.longitudes;
    sweep.iHighlightLatMod = shape.sweep.latitude_highlight;
    sweep.iHighlightLonMod = shape.sweep.longitude_highlight;
    shape_rows[std::to_underlying(shape.kind)].record(
        {.recorder = recorder,
            .capped = magic_enum::enum_flags_test(shape.flags, rhino_shape_flags_capped),
            .normal = normal_of(shape),
            .sweep = identical(shape.sweep, rhino_sweep{}) ? nullptr : &sweep});
    return std::move(recorder).take();
}

// --- [BUILDS]

auto outlined(const std::optional<Primitive_cache::Gradient>& gradient, std::vector<Stroke> strokes) -> Primitive_cache {
    ON_Plane plane;
    const bool closed = !strokes.empty() && strokes.front().curve->IsClosed();
    auto hatched = closed && strokes.front().curve->IsPlanar(&plane) ? fill_of(gradient, plane, strokes) : nullptr;
    return {.strokes = std::move(strokes), .fill = std::move(hatched)};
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

constexpr auto topology_stroke = [](std::unique_ptr<ON_Curve> curve) static { return curve ? std::optional{Stroke{.curve = std::move(curve)}} : std::nullopt; };

auto topology_strokes(std::ranges::input_range auto&& curves) -> Primitive_cache {
    return {.strokes = curves | std::views::transform(topology_stroke) | std::views::join | std::views::as_rvalue | std::ranges::to<std::vector>()};
}

auto shows_edge(rhino_geometry_display display, std::invocable auto boundary, std::invocable auto feature) -> bool {
    switch (display) {
    case rhino_geometry_display_boundary:
        return std::invoke(boundary);
    case rhino_geometry_display_features:
        return std::invoke(feature);
    case rhino_geometry_display_default:
    case rhino_geometry_display_faces:
    case rhino_geometry_display_edges:
    case rhino_geometry_display_silhouette:
        return true;
    }
    std::unreachable();
}

auto brep_edges(const ON_Brep& brep, const rhino_geometry_primitive& geometry) -> Primitive_cache {
    const auto shown = [&](const ON_BrepEdge& edge) {
        return shows_edge(geometry.display, [&] { return edge.m_ti.Count() == 1; }, [&] { return !edge.IsSmoothManifoldEdge(geometry.feature_angle); });
    };
    return topology_strokes(brep.m_E | std::views::filter(shown) | std::views::transform([](const ON_BrepEdge& edge) static { return std::unique_ptr<ON_Curve>{edge.DuplicateCurve()}; }));
}

auto mesh_edges(const ON_Mesh& mesh, const rhino_geometry_primitive& geometry) -> Primitive_cache {
    const ON_MeshTopology& topology = mesh.Topology();
    const ON_3dPointListRef vertices{&mesh};
    const auto normal_of = [&](const ON_MeshFace& face) {
        ON_3dVector normal = ON_3dVector::ZeroVector;
        return face.ComputeFaceNormal(vertices, normal) && normal.Unitize() ? normal : ON_3dVector::UnsetVector;
    };
    const bool features = geometry.display == rhino_geometry_display_features;
    const auto normals = features ? mesh.m_F | std::views::transform(normal_of) | std::ranges::to<std::vector>() : std::vector<ON_3dVector>{};
    const double cosine = std::cos(geometry.feature_angle);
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
    return topology_strokes(
        std::views::indices(topology.TopEdgeCount()) | std::views::filter(exposed) | std::views::transform([&](int index) { return std::make_unique<ON_LineCurve>(topology.TopEdgeLine(index)); }));
}

auto subd_edges(const ON_SubD& subd, rhino_geometry_display display) -> Primitive_cache {
    const auto shown = [display](const ON_SubDEdge& held) {
        return shows_edge(display, [&] { return held.FaceCount() == 1U; }, [&] { return held.FaceCount() != 2U || held.IsCrease() || held.IsSharp(); });
    };
    auto [_, strokes] = std::ranges::fold_left(std::views::indices(subd.EdgeCount()), std::pair{subd.EdgeIterator(), std::vector<Stroke>{}}, [&](auto prior, unsigned int) {
        auto& [cursor, collected] = prior;
        const auto edge = values::borrowed(cursor++);
        collected.append_range(topology_stroke(std::unique_ptr<ON_Curve>{edge && shown(*edge) ? edge->EdgeSurfaceCurve(true) : nullptr}) | std::views::as_rvalue);
        return prior;
    });
    return {.strokes = std::move(strokes)};
}

auto build_geometry(const Reader& reader, const rhino_geometry_primitive& geometry, const std::optional<Primitive_cache::Gradient>& gradient) -> Primitive_cache {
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
    const auto solid = [](Solid value) static { return Primitive_cache{.solid = std::make_unique<Solid>(std::move(value))}; };
    const auto with_brep = [&](const std::shared_ptr<const ON_Brep>& form) {
        const auto shaded = [&] {
            auto edges = display == rhino_geometry_display_default ? form->m_E | std::views::transform(nurbs_of) | std::views::join | std::ranges::to<std::vector>() : std::vector<ON_NurbsCurve>{};
            return solid(Solid{.form = form, .edges = std::move(edges), .material = material()});
        };
        return !form ? Primitive_cache{} : wires ? brep_edges(*form, geometry) : display == rhino_geometry_display_silhouette ? solid(Solid{.form = form}) : shaded();
    };
    return reader.rows().geometries[geometry.geometry].visit(values::Overloaded{
        [&](const std::shared_ptr<const ON_Curve>& curve) {
            auto strokes = stroke_of(std::unique_ptr<ON_Curve>{curve->DuplicateCurve()}, {});
            return wires ? Primitive_cache{.strokes = std::move(strokes)} : outlined(gradient, std::move(strokes));
        },
        [&](const std::shared_ptr<const ON_Hatch>& hatch) {
            std::vector<Stroke> strokes = std::views::indices(hatch->LoopCount())
                                          | std::views::transform([&hatch](int loop) { return Stroke{.curve = std::unique_ptr<ON_Curve>{hatch->LoopCurve3d(loop)}}; })
                                          | std::ranges::to<std::vector>();
            std::erase_if(strokes, [](const Stroke& stroke) { return stroke.curve == nullptr; });
            return Primitive_cache{.strokes = std::move(strokes), .fill = wires ? nullptr : grade(decltype(Primitive_cache::fill){hatch->Duplicate()}, gradient)};
        },
        [&](const std::shared_ptr<const ON_Mesh>& mesh) {
            const auto silhouette = [&] {
                auto object = std::make_unique<CRhinoMeshObject>();
                object->SetMesh(mesh);
                return solid(Solid{.silhouette = std::move(object)});
            };
            return wires ? mesh_edges(*mesh, geometry) : display == rhino_geometry_display_silhouette ? silhouette() : solid(Solid{.material = material()});
        },
        with_brep,
        [&](const std::shared_ptr<const ON_Surface>& surface) { return with_brep(std::shared_ptr<const ON_Brep>{surface->BrepForm()}); },
        [&](const std::shared_ptr<const ON_SubD>& subd) {
            return wires                                          ? subd_edges(*subd, display)
                   : display == rhino_geometry_display_silhouette ? with_brep(std::shared_ptr<const ON_Brep>{subd->BrepForm()})
                                                                  : solid(Solid{.subd = CRhinoSubDDisplay::Create(*subd), .material = material()});
        },
        [](const std::shared_ptr<const ON_Annotation>& annotation) {
            return Primitive_cache{.solid = std::make_unique<Solid>(Solid{.annotation = decltype(Solid::annotation){annotation->Duplicate()}})};
        },
        [](const values::One_of<std::shared_ptr<const ON_PointCloud>, std::shared_ptr<const ON_TextDot>, std::shared_ptr<const ON_Light>, std::shared_ptr<const ON_NurbsCage>> auto&) static {
            return Primitive_cache{};
        }
    });
}

auto build_sector(const Reader& reader, const rhino_sector& sector, const std::optional<Primitive_cache::Gradient>& gradient) -> Primitive_cache {
    const double inner = evaluate(reader, sector.inner);
    const double outer = evaluate(reader, sector.outer);
    const double from = evaluate(reader, sector.from);
    const double to = evaluate(reader, sector.to);
    const ON_Plane plane = frame_at(reader, sector.plane, sector.origin);
    const auto [low, high] = std::ranges::minmax({from, to});
    const bool full = high - low >= ON_2PI || equal(high - low, ON_2PI);
    const ON_Interval angles{low, full ? low + ON_2PI : high};
    const auto arc_at = [&](double radius) { return std::make_unique<ON_ArcCurve>(ON_Arc{ON_Circle{plane, radius}, angles}); };
    const auto arc = [&] {
        std::unique_ptr<ON_Curve> curve = arc_at(outer);
        const bool directed = from <= to || curve->Reverse();
        return Primitive_cache{.strokes = stroke_of(directed ? std::move(curve) : nullptr, heads_of(sector.start_arrow, sector.end_arrow))};
    };
    const auto region = [&] {
        std::unique_ptr<ON_Curve> hub = inner > 0.0 ? arc_at(inner) : nullptr;
        const auto annulus = [&] {
            auto loops = stroke_of(arc_at(outer), {});
            loops.append_range(stroke_of(std::move(hub), {}) | std::views::as_rvalue);
            return loops;
        };
        const auto wedge = [&] {
            auto boundary = std::make_unique<ON_PolyCurve>();
            const auto append = [&](std::unique_ptr<ON_Curve> curve) { return boundary->Append(curve.get()) && curve.release() != nullptr; };
            const auto reach = [&](const ON_3dPoint& end) { return append(std::make_unique<ON_LineCurve>(boundary->PointAtEnd(), end)); };
            const bool found = append(arc_at(outer)) && reach(hub ? hub->PointAtEnd() : plane.origin) && (!hub || (hub->Reverse() && append(std::move(hub)))) && reach(boundary->PointAtStart());
            return stroke_of(found ? std::move(boundary) : nullptr, {});
        };
        auto loops = full ? annulus() : wedge();
        auto hatched = fill_of(gradient, plane, loops);
        return Primitive_cache{.strokes = std::move(loops), .fill = std::move(hatched)};
    };
    return outer <= 0.0 ? Primitive_cache{} : equal(outer, inner) ? arc() : region();
}

auto build_path(const Reader& reader, const rhino_path& path, const std::optional<Primitive_cache::Gradient>& gradient) -> Primitive_cache {
    auto curve = path.places.count > 0U ? curve_of(reader, path.places, path.degree, path.flags) : curve_through(samples_of(reader, path), path.degree, path.flags);
    return outlined(gradient, stroke_of(std::move(curve), heads_of(path.start_arrow, path.end_arrow)));
}

auto cache_of(const Reader& reader, const Primitive& row, const std::optional<Primitive_cache::Gradient>& gradient) -> Primitive_cache {
    return row.shape.visit(values::Overloaded{
        [&](const rhino_geometry_primitive& geometry) { return build_geometry(reader, geometry, gradient); },
        [&](const rhino_sector& sector) { return build_sector(reader, sector, gradient); },
        [&](const rhino_path& path) { return build_path(reader, path, gradient); },
        [&reader](const rhino_ruler& ruler) {
            const auto track = track_of(reader, ruler.rail);
            return Primitive_cache{.strokes = stroke_of(track ? ruler_curve_of(reader, ruler, *track) : nullptr, {})};
        },
        [](const rhino_shape& shape) { return Primitive_cache{.strokes = record_shape(shape)}; },
        [](const values::One_of<rhino_place, rhino_label, rhino_image, rhino_uuid, rhino_field, rhino_burst, rhino_inset> auto&) static { return Primitive_cache{}; }
    });
}

auto extent_of(const Reader& reader, std::uint32_t primitive, const Primitive_cache& built) -> ON_BoundingBox {
    const auto stated = as<rhino_geometry_primitive>(reader.rows().primitives[primitive]).transform([&reader](const rhino_geometry_primitive& geometry) {
        return reader.rows().geometries[geometry.geometry].visit([](const auto& held) static { return held->BoundingBox(); });
    });
    const auto filled = values::borrowed(built.fill.get()).transform([](const ON_Hatch& hatch) static { return hatch.BoundingBox(); });
    return std::ranges::fold_left(
        built.strokes | std::views::transform(&Stroke::bounds), united(stated.value_or(ON_BoundingBox::EmptyBoundingBox), filled.value_or(ON_BoundingBox::EmptyBoundingBox)), united);
}

}

// --- [PRIMITIVES]

auto Stroke::lines(ON_Interval span) -> std::span<const ON_Line> {
    const auto rebuild = [&] -> std::span<const ON_Line> {
        const auto chords = [&] {
            ON_PolylineCurve polyline;
            const bool converted = (span == curve->Domain() && curve->IsPolyline(&polyline.m_pline) > 1)
                                   || RhinoConvertCurveToPolyline(*curve, 0, 0, ON_DEFAULT_ANGLE_TOLERANCE, 0.0, 0.0, 0.0, 0.0, 0.0, polyline, true, &span);
            return converted ? polyline.m_pline
                                   | std::views::pairwise_transform([](const ON_3dPoint& from, const ON_3dPoint& to) { return ON_Line{from, to}; })
                                   | std::views::filter([](const ON_Line& line) { return line.IsValid(); })
                                   | std::ranges::to<std::vector>()
                             : std::vector<ON_Line>{};
        };
        segments = curve->IsLinear() ? std::vector{ON_Line{curve->PointAt(span.Min()), curve->PointAt(span.Max())}} : chords();
        segmented = span;
        cache.Reset();
        return segments;
    };
    return segmented == span ? std::span<const ON_Line>{segments} : rebuild();
}

auto document_of(const Evaluation& evaluation) -> std::optional<const CRhinoDoc&> {
    return values::borrowed<const CRhinoViewport>(CRhinoViewport::FromRuntimeSerialNumber(evaluation.viewport)).and_then([](const CRhinoViewport& viewport) {
        return values::borrowed<const CRhinoDoc>(CRhinoDoc::FromRuntimeSerialNumber(viewport.DocumentRuntimeSerialNumber()));
    });
}

auto object_of(std::optional<const CRhinoDoc&> document, const rhino_uuid& id) -> std::optional<const CRhinoObject&> {
    return document.and_then([&id](const CRhinoDoc& found) { return values::borrowed(CRhinoObject::FromId(found.RuntimeSerialNumber(), std::bit_cast<ON_UUID>(id))); });
}

auto snaps_of(const rhino_shape& shape) noexcept -> eRhSnapGeom {
    return shape.kind == rhino_shape_kind_plane && normal_of(shape) == CRhinoWidgetGeometry::dn_none ? sng_plane_uv : shape_rows[std::to_underlying(shape.kind)].snaps;
}

auto image_box_of(const Reader& reader, const rhino_image& image, const ON_Xform& screen) -> ON_BoundingBox {
    const ON_3dPoint anchor = place_of(reader, image.at);
    const ON_4dPoint projected = anchor.IsValid() ? screen * ON_4dPoint{anchor} : ON_4dPoint::Zero;
    const auto boxed = [&] {
        const ON_2dPoint at{ON_3dPoint{projected}};
        const ON_2dVector half = 0.5 * reader.evaluation().dpi * ON_2dVector{evaluate(reader, image.width), evaluate(reader, image.height)};
        return at.IsValid() ? ON_BoundingBox{at - half, at + half} : ON_BoundingBox::EmptyBoundingBox;
    };
    return projected.w > 0.0 ? boxed() : ON_BoundingBox::EmptyBoundingBox;
}

auto curve_of(const Reader& reader, rhino_range places, int degree, rhino_path_flags flags) -> std::unique_ptr<ON_Curve> { return curve_through(places_of(reader, places), degree, flags); }

auto render_form(Solid& solid, CRhinoCacheHandle& filled, std::optional<const CRhinoDoc&> document) -> std::optional<const ON_Brep&> {
    const auto meshed = [&](const ON_Brep& source) -> const ON_Brep& {
        const ON_MeshParameters& parameters = document ? document->Properties().RenderMeshParameters() : ON_MeshParameters::FastRenderMesh;
        const ON_SHA1_Hash key = parameters.GeometrySettingsHash();
        const auto renewed = [&] -> const Render_form& {
            filled.Reset();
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
        std::optional<Primitive_cache::Gradient> gradient = gradient_of(reader, stated.fill);
        Primitive_cache built = cache_of(reader, stated, gradient);
        std::ranges::for_each(built.strokes, [](Stroke& stroke) {
            const bool arrowed = std::ranges::any_of(stroke.heads, [](ON_Arrowhead::arrow_type head) static { return head != ON_Arrowhead::arrow_type::None; });
            double length = 0.0;
            stroke.nurbs = nurbs_of(*stroke.curve);
            stroke.bounds = stroke.curve->BoundingBox();
            stroke.length = arrowed && stroke.curve->GetLength(&length) ? std::optional{length} : std::nullopt;
        });
        const auto hatch_pattern = [&] {
            ON_HatchLine line;
            line.SetAngleRadians(stated.hatch_angle);
            line.SetOffset(ON_2dVector::YAxis);
            auto pattern = std::make_unique<ON_HatchPattern>();
            pattern->SetFillType(ON_HatchPattern::HatchFillType::Lines);
            pattern->AddHatchLine(line);
            return pattern;
        };
        built.gradient = std::move(gradient);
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
