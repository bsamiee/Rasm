#include <ankerl/unordered_dense.h>
#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string_view>
#include <utility>
#include <vector>

#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/core/status.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/formats.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/rulers.hpp"
#include "rhino/interactive/scene/screen.hpp"

namespace rasm::rhino::scene {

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
        add(assign_range(corners, std::array{corner_a, corner_b, corner_c, corner_d, corner_a}) ? std::make_unique<ON_PolylineCurve>(corners) : nullptr, ON_Arrowhead::arrow_type::None);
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

auto samples_of(const Reader& reader, const rasm_rhino_path& path) {
    const std::span<const rasm_rhino_scalar> samples = slice(reader.rows().scalars, path.samples);
    const std::span<const rasm_rhino_scalar> spans = slice(reader.rows().scalars, path.spans);
    const auto value = [&](const rasm_rhino_scalar& scalar) noexcept { return evaluate(reader, scalar); };
    const ON_Interval abscissa{value(spans[0]), value(spans[1])};
    const ON_Interval ordinate{value(spans[2]), value(spans[3])};
    const auto last = static_cast<double>(samples.size() - 1U);
    return std::views::indices(samples.size()) | std::views::transform([&reader, samples, abscissa, ordinate, last](std::size_t index) {
        return ON_3dPoint{abscissa.ParameterAt(static_cast<double>(index) / last), ordinate.ParameterAt(evaluate(reader, samples[index])), 0.0};
    });
}

// --- [DIGESTS]

auto digest_of(const Reader& reader, std::uint32_t primitive) -> std::uint64_t {
    const Primitive& row = reader.rows().primitives[primitive];
    const std::uint64_t seed = mixed(mixed(0U, reader.list().defined), std::uint64_t{primitive});
    const auto measured = [&](const rasm_rhino_label& label) {
        const Evaluation& evaluation = reader.evaluation();
        const ON_wString text = readout_text_of(reader, label.readout, document_of(evaluation));
        const double size = evaluate(reader, std::span{style_of(reader, reader.row().style).states}[reader.placement().state].font_size);
        const std::uint64_t written = ankerl::unordered_dense::hash<std::wstring_view>{}({static_cast<const wchar_t*>(text), static_cast<std::size_t>(text.Length())});
        return mixed(mixed(seed, std::array{written, std::uint64_t{evaluation.dark}}), std::array{evaluation.dpi, size});
    };
    const auto evaluated = [&] {
        std::uint64_t digest = seed;
        const Scalar_walk walk{std::cref(reader.rows()), [&](const rasm_rhino_scalar& scalar) { digest = mixed(digest, evaluate(reader, scalar)); }};
        walk(row);
        return digest;
    };
    return row.shape.visit(Overloaded{measured, [&](const auto&) { return evaluated(); }});
}

// --- [CURVES]

auto curve_through(const std::ranges::sized_range auto& source, int degree, rasm_rhino_path_flags flags) -> std::unique_ptr<ON_Curve> {
    const bool closed = magic_enum::enum_flags_test(flags, rasm_rhino_path_flags_closed);
    ON_3dPointArray points;
    const int count = assign_range(points, source) ? points.Count() : 0;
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
            const int order = std::min(usable_degree + 1, count);
            auto curve = std::make_unique<ON_NurbsCurve>();
            const bool made = closed ? curve->CreatePeriodicUniformNurbs(3, order, count, points.Array()) : curve->CreateClampedUniformNurbs(3, order, count, points.Array());
            return made ? std::unique_ptr<ON_Curve>{std::move(curve)} : nullptr;
        };
        return magic_enum::enum_flags_test(flags, rasm_rhino_path_flags_interpolated) ? std::unique_ptr<ON_Curve>{RhinoInterpCurve(usable_degree, points, nullptr, nullptr, closed ? 3 : 0)}
                                                                                      : control();
    };
    return count < 2 ? nullptr : degree <= 1 ? linear() : nonlinear();
}

auto heads_of(rasm_rhino_arrow_type start, rasm_rhino_arrow_type end) -> decltype(Stroke::heads) {
    return {ON_Arrowhead::ArrowTypeFromUnsigned(static_cast<unsigned int>(start)), ON_Arrowhead::ArrowTypeFromUnsigned(static_cast<unsigned int>(end))};
}

// --- [FILLS]

auto grade(const Reader& reader, rasm_rhino_range fill, decltype(Primitive_cache::fill) hatch) -> decltype(Primitive_cache::fill) {
    std::ranges::for_each(slice(reader.rows().gradients, fill).first(std::min(fill.count, 1U)), [&](const rasm_rhino_gradient& gradient) {
        const auto stops = simple_array_of(slice(reader.rows().stops, gradient.stops),
            [&](const rasm_rhino_stop& stop) { return ON_ColorStop{color_at(reader, stop.color_components, stop.color), evaluate(reader, stop.position)}; });
        const auto _ = stops.transform([&](const ON_SimpleArray<ON_ColorStop>& colors) {
            hatch->SetGradientType(static_cast<ON_GradientType>(gradient.type));
            hatch->SetGradientColors(colors);
            hatch->SetGradientEndPoints(place_of(reader, gradient.from), place_of(reader, gradient.to));
            hatch->SetGradientRepeat(evaluate(reader, gradient.repeat));
        });
    });
    return hatch;
}

auto fill_of(const Reader& reader, rasm_rhino_range fill, const ON_Plane& plane, std::span<const Stroke> loops) -> decltype(Primitive_cache::fill) {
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
    return complete && hatch->LoopCount() > 0 ? grade(reader, fill, std::move(hatch)) : nullptr;
}

// --- [SHAPES]

auto is_capped(const rasm_rhino_shape& shape) noexcept -> bool { return magic_enum::enum_flags_test(shape.flags, rasm_rhino_shape_flags_capped); }

auto normal_of(const rasm_rhino_shape& shape) noexcept -> CRhinoWidgetGeometry::eDrawNormal {
    const bool backward = magic_enum::enum_flags_test(shape.flags, rasm_rhino_shape_flags_normal_backward);
    return magic_enum::enum_flags_test(shape.flags, rasm_rhino_shape_flags_normal_forward) ? (backward ? CRhinoWidgetGeometry::dn_both : CRhinoWidgetGeometry::dn_forward)
                                                                                           : (backward ? CRhinoWidgetGeometry::dn_backward : CRhinoWidgetGeometry::dn_none);
}

struct Shape_row {
    auto (*record)(Recorder& recorder, const rasm_rhino_shape& shape, const CRhinoWidgetGeometry::CSweep* _Nullable sweep) -> void;
    eRhSnapGeom snaps;
};

constexpr std::array shape_rows{
    Shape_row{
        .record = [](Recorder& recorder,
                      const rasm_rhino_shape&,
                      const CRhinoWidgetGeometry::CSweep* _Nullable) static { Shape_source{}.AddBoxToDrawCache(recorder, ON_Xform::IdentityTransformation, ON_nil_uuid); },
        .snaps = sng_box,
    },
    Shape_row{
        .record =
            [](Recorder& recorder, const rasm_rhino_shape& shape, const CRhinoWidgetGeometry::CSweep* _Nullable) static {
                Shape_source{}.AddPlaneToDrawCache(recorder, ON_Xform::IdentityTransformation, ON_nil_uuid, is_capped(shape), normal_of(shape));
            },
        .snaps = sng_plane_uvw,
    },
    Shape_row{
        .record = [](Recorder& recorder,
                      const rasm_rhino_shape&,
                      const CRhinoWidgetGeometry::CSweep* _Nullable sweep) static { Shape_source{}.AddEllipsoidToDrawCache(recorder, ON_Xform::IdentityTransformation, ON_nil_uuid, sweep); },
        .snaps = sng_sphere,
    },
    Shape_row{
        .record =
            [](Recorder& recorder, const rasm_rhino_shape& shape, const CRhinoWidgetGeometry::CSweep* _Nullable sweep) static {
                Shape_source{}.AddCylinderToDrawCache(recorder, ON_Xform::IdentityTransformation, ON_nil_uuid, is_capped(shape), sweep);
            },
        .snaps = sng_cylinder,
    },
};
static_assert(shape_rows.size() == magic_enum::enum_count<rasm_rhino_shape_kind>());

auto record_shape(const rasm_rhino_shape& shape) -> std::vector<Stroke> {
    Recorder recorder{std::bit_cast<ON_Xform>(shape.unit)};
    CRhinoWidgetGeometry::CSweep sweep;
    sweep.angles = {.dHorzSweepSta = shape.sweep.horizontal.t0, .dHorzSweepEnd = shape.sweep.horizontal.t1, .dVertSweepSta = shape.sweep.vertical.t0, .dVertSweepEnd = shape.sweep.vertical.t1};
    sweep.iNumLat = shape.sweep.latitudes;
    sweep.iNumLon = shape.sweep.longitudes;
    sweep.iHighlightLatMod = shape.sweep.latitude_highlight;
    sweep.iHighlightLonMod = shape.sweep.longitude_highlight;
    shape_rows[std::to_underlying(shape.kind)].record(recorder, shape, identical(shape.sweep, rasm_rhino_sweep{}) ? nullptr : &sweep);
    return std::move(recorder).take();
}

// --- [BUILDS]

auto outlined(const Reader& reader, rasm_rhino_range fill, std::vector<Stroke> strokes) -> Primitive_cache {
    ON_Plane plane;
    auto hatched = !strokes.empty() && strokes.front().curve->IsClosed() && strokes.front().curve->IsPlanar(&plane) ? fill_of(reader, fill, plane, strokes) : nullptr;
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
        const auto _ = mesh && face.SetMesh(ON::render_mesh, mesh);
    });
    return form;
}

auto build_geometry(const Reader& reader, const rasm_rhino_geometry_primitive& geometry, rasm_rhino_range fill) -> Primitive_cache {
    const ON_wString& texture = text_of(reader.rows(), geometry.texture);
    const auto textured = [&] {
        ON_Material material;
        material.SetDiffuse(ON_Color::White);
        material.SetDisableLighting(true);
        material.AddTexture(static_cast<const wchar_t*>(texture), ON_Texture::TYPE::bitmap_texture);
        return material;
    };
    const auto shaded = [&](std::shared_ptr<const ON_Brep> form, CRhinoSubDDisplay subd) {
        return Primitive_cache{
            .solid = std::make_unique<Solid>(Solid{.form = std::move(form), .subd = std::move(subd), .material = CDisplayPipelineMaterial{texture.IsEmpty() ? ON_Material{} : textured()}}),
        };
    };
    return reader.rows().geometries[geometry.geometry].visit(Overloaded{
        [&](const std::shared_ptr<const ON_Curve>& curve) { return outlined(reader, fill, stroke_of(std::unique_ptr<ON_Curve>{curve->DuplicateCurve()}, {})); },
        [&](const std::shared_ptr<const ON_Hatch>& hatch) {
            std::vector<Stroke> strokes = std::views::iota(0, hatch->LoopCount())
                                          | std::views::transform([&hatch](int loop) { return Stroke{.curve = std::unique_ptr<ON_Curve>{hatch->LoopCurve3d(loop)}}; })
                                          | std::ranges::to<std::vector>();
            std::erase_if(strokes, [](const Stroke& stroke) { return stroke.curve == nullptr; });
            return Primitive_cache{.strokes = std::move(strokes), .fill = grade(reader, fill, decltype(Primitive_cache::fill){hatch->Duplicate()})};
        },
        [&](const std::shared_ptr<const ON_Mesh>&) { return shaded(nullptr, {}); },
        [&](const std::shared_ptr<const ON_Brep>& brep) { return shaded(brep, {}); },
        [&](const std::shared_ptr<const ON_Surface>& surface) { return shaded(std::shared_ptr<const ON_Brep>{surface->BrepForm()}, {}); },
        [&](const std::shared_ptr<const ON_SubD>& subd) { return shaded(nullptr, CRhinoSubDDisplay::Create(*subd)); },
        [](const std::shared_ptr<const ON_Annotation>& annotation) {
            return Primitive_cache{.solid = std::make_unique<Solid>(Solid{.annotation = decltype(Solid::annotation){annotation->Duplicate()}})};
        },
        [](const auto&) { return Primitive_cache{}; },
    });
}

auto build_sector(const Reader& reader, const rasm_rhino_sector& sector, rasm_rhino_range fill) -> Primitive_cache {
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
        auto hatched = fill_of(reader, fill, plane, loops);
        return Primitive_cache{.strokes = std::move(loops), .fill = std::move(hatched)};
    };
    return outer <= 0.0 ? Primitive_cache{} : equal(outer, inner) ? arc() : region();
}

auto build_path(const Reader& reader, const rasm_rhino_path& path, rasm_rhino_range fill) -> Primitive_cache {
    auto curve = path.places.count > 0U ? curve_of(reader, path.places, path.degree, path.flags) : curve_through(samples_of(reader, path), path.degree, path.flags);
    return outlined(reader, fill, stroke_of(std::move(curve), heads_of(path.start_arrow, path.end_arrow)));
}

auto build_label(const Reader& reader, const rasm_rhino_label& label) -> Primitive_cache {
    const rasm_rhino_style& style = style_of(reader, reader.row().style);
    ON_wString text = readout_text_of(reader, label.readout, document_of(reader.evaluation()));
    const auto measured = [&] { return measure(std::move(text), reader.rows(), style, evaluate(reader, std::span{style.states}[reader.placement().state].font_size), reader.evaluation().dpi); };
    return Primitive_cache{.runs = std::vector<Run>{std::from_range, text.IsNotEmpty() ? std::optional{measured()} : std::nullopt}};
}

auto cache_of(const Reader& reader, std::uint32_t primitive) -> Primitive_cache {
    const Primitive& row = reader.rows().primitives[primitive];
    return row.shape.visit(Overloaded{
        [&reader, fill = row.fill](const rasm_rhino_geometry_primitive& geometry) { return build_geometry(reader, geometry, fill); },
        [&reader, fill = row.fill](const rasm_rhino_sector& sector) { return build_sector(reader, sector, fill); },
        [&reader, fill = row.fill](const rasm_rhino_path& path) { return build_path(reader, path, fill); },
        [&reader](const rasm_rhino_ruler& ruler) { return Primitive_cache{.strokes = stroke_of(ruler_curve_of(reader, ruler), {})}; },
        [](const rasm_rhino_shape& shape) { return Primitive_cache{.strokes = record_shape(shape)}; },
        [&reader](const rasm_rhino_label& label) { return build_label(reader, label); },
        [](const auto&) { return Primitive_cache{}; },
    });
}

auto nurbs_of(const ON_Curve& curve) -> std::optional<ON_NurbsCurve> {
    ON_NurbsCurve converted;
    return curve.GetNurbForm(converted) != 0 ? std::optional{std::move(converted)} : std::nullopt;
}

auto extent_of(const Reader& reader, std::uint32_t primitive, const Primitive_cache& built) -> ON_BoundingBox {
    ON_BoundingBox box = ON_BoundingBox::EmptyBoundingBox;
    std::ranges::for_each(as<rasm_rhino_geometry_primitive>(reader.rows().primitives[primitive]),
        [&](const rasm_rhino_geometry_primitive& geometry) { box.Union(reader.rows().geometries[geometry.geometry].visit([](const auto& held) { return held->BoundingBox(); })); });
    std::ranges::for_each(borrowed(built.fill.get()), [&box](const ON_Hatch& hatch) { hatch.GetBoundingBox(box, true); });
    std::ranges::for_each(built.strokes, [&box](const Stroke& stroke) { box.Union(stroke.bounds); });
    return box;
}

}

// --- [PRIMITIVES]

auto document_of(const Evaluation& evaluation) -> std::optional<const CRhinoDoc&> {
    const CRhinoViewport* const viewport = CRhinoViewport::FromRuntimeSerialNumber(evaluation.viewport);
    return borrowed<const CRhinoDoc>(viewport == nullptr ? nullptr : CRhinoDoc::FromRuntimeSerialNumber(viewport->DocumentRuntimeSerialNumber()));
}

auto object_of(std::optional<const CRhinoDoc&> document, const rasm_rhino_uuid& id) -> std::optional<const CRhinoObject&> {
    return document.and_then([&id](const CRhinoDoc& found) { return borrowed(CRhinoObject::FromId(found.RuntimeSerialNumber(), std::bit_cast<ON_UUID>(id))); });
}

auto snaps_of(const rasm_rhino_shape& shape) noexcept -> eRhSnapGeom {
    return shape.kind == rasm_rhino_shape_kind_plane && normal_of(shape) == CRhinoWidgetGeometry::dn_none ? sng_plane_uv : shape_rows[std::to_underlying(shape.kind)].snaps;
}

auto image_box_of(const Reader& reader, const rasm_rhino_image& image, const ON_Xform& screen) -> ON_BoundingBox {
    const ON_2dPoint at{screen * place_of(reader, image.at)};
    const ON_2dVector half = 0.5 * reader.evaluation().dpi * ON_2dVector{evaluate(reader, image.width), evaluate(reader, image.height)};
    return ON_BoundingBox{at - half, at + half};
}

auto curve_of(const Reader& reader, rasm_rhino_range places, int degree, rasm_rhino_path_flags flags) -> std::unique_ptr<ON_Curve> { return curve_through(places_of(reader, places), degree, flags); }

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
    return borrowed(solid.form.get()).and_then([&](const ON_Brep& source [[clang::lifetimebound]]) -> std::optional<const ON_Brep&> {
        return solid.rendered || std::ranges::any_of(source.m_F, needs_render_mesh) ? meshed(source) : source;
    });
}

auto build(const Reader& reader, std::uint32_t primitive) -> const Primitive_cache& {
    Primitive_cache& held = reader.cache(primitive);
    const std::uint64_t digest = digest_of(reader, primitive);
    const auto rebuilt = [&] -> const Primitive_cache& {
        Primitive_cache built = cache_of(reader, primitive);
        std::ranges::for_each(built.strokes, [](Stroke& stroke) {
            const bool arrowed = std::ranges::any_of(stroke.heads, [](ON_Arrowhead::arrow_type head) static { return head != ON_Arrowhead::arrow_type::None; });
            double length = 0.0;
            stroke.nurbs = nurbs_of(*stroke.curve);
            stroke.bounds = stroke.curve->BoundingBox();
            stroke.length = arrowed && stroke.curve->GetLength(&length) ? std::optional{length} : std::nullopt;
        });
        std::ranges::for_each(borrowed(built.solid.get()), [](Solid& solid) {
            std::ranges::for_each(borrowed(solid.form.get()), [&solid](const ON_Brep& form) { solid.edges.assign_range(form.m_E | std::views::transform(nurbs_of) | std::views::join); });
        });
        built.bounds = extent_of(reader, primitive, built);
        built.marks = std::move(held.marks);
        built.digest = digest;
        held = std::move(built);
        return held;
    };
    return held.digest == digest ? held : rebuilt();
}

}
