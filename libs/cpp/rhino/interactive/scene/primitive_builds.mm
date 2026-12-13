#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <boost/scope/scope_exit.hpp>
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
        auto drawable = placed && placed->Transform(unit_) ? std::optional{std::move(placed)} : std::nullopt;
        std::ranges::for_each(drawable, [&](std::unique_ptr<ON_Curve>& geometry) {
            strokes_.push_back(Stroke{.curve = std::move(geometry), .heads = {ON_Arrowhead::arrow_type::None, head}, .inked = !ON_Color{attribute_.m_col}.IsUnset()});
        });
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

auto cache_digest_of(const Reader& reader, std::uint32_t primitive) -> ON_SHA1_Hash {
    const Rows& rows = reader.rows();
    const Primitive& row = rows.primitives[primitive];
    ON_SHA1 sha1;
    const auto read = [&](const rasm_rhino_scalar& scalar) { sha1.AccumulateDouble(evaluate(reader, scalar)); };
    const auto run = [&](rasm_rhino_range range) { std::ranges::for_each(slice(rows.scalars, range), read); };
    const auto place = [&](const rasm_rhino_place& at) { std::ranges::for_each(std::array{at.x, at.y, at.z}, read); };
    const rasm_rhino_primitive_kind kind = row.shape.visit(Overloaded{
        [](const rasm_rhino_geometry_primitive&) { return rasm_rhino_primitive_kind_geometry; },
        [](const rasm_rhino_place&) { return rasm_rhino_primitive_kind_point; },
        [](const rasm_rhino_sector&) { return rasm_rhino_primitive_kind_sector; },
        [](const rasm_rhino_path&) { return rasm_rhino_primitive_kind_path; },
        [](const rasm_rhino_ruler&) { return rasm_rhino_primitive_kind_ruler; },
        [](const rasm_rhino_shape&) { return rasm_rhino_primitive_kind_shape; },
        [](const rasm_rhino_label&) { return rasm_rhino_primitive_kind_label; },
        [](const rasm_rhino_image&) { return rasm_rhino_primitive_kind_image; },
        [](const rasm_rhino_uuid&) { return rasm_rhino_primitive_kind_object; },
    });
    sha1.AccumulateUnsigned64(reader.list().defined);
    sha1.AccumulateUnsigned32(std::to_underlying(kind));
    std::ranges::for_each(slice(rows.gradients, row.fill), [&](const rasm_rhino_gradient& gradient) {
        place(gradient.from);
        place(gradient.to);
        read(gradient.repeat);
        std::ranges::for_each(slice(rows.stops, gradient.stops), [&](const rasm_rhino_stop& stop) {
            read(stop.position);
            run(stop.color_components);
        });
    });
    row.shape.visit(Overloaded{
        [&](const rasm_rhino_sector& sector) {
            std::ranges::for_each(std::array{sector.inner, sector.outer, sector.from, sector.to}, read);
            place(sector.origin);
        },
        [&](const rasm_rhino_path& path) { std::ranges::for_each(std::array{path.places, path.samples, path.spans}, run); },
        [&](const rasm_rhino_ruler& ruler) {
            const rasm_rhino_rail& rail = rows.rails[ruler.rail];
            std::ranges::for_each(std::array{ruler.drawn_from, ruler.drawn_to, rail.from, rail.to}, read);
            run(rail.places);
            std::ranges::for_each(slice(rows.graduations, ruler.graduations), run, &rasm_rhino_graduation::marks);
        },
        [&](const rasm_rhino_label& label) {
            sha1.AccumulateString(readout_text_of(reader, label.readout, document_of(reader.evaluation())));
            sha1.AccumulateBool(reader.evaluation().dark);
            sha1.AccumulateDouble(reader.evaluation().dpi);
            read(std::span{style_of(reader, reader.row().style).states}[reader.placement().state].font_size);
        },
        [](const auto&) {},
    });
    return sha1.Hash();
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

auto stroke_of(std::unique_ptr<ON_Curve> curve, decltype(Stroke::heads) heads) -> std::vector<Stroke> {
    const auto make_stroke = [&] {
        const auto visible_heads = curve->IsClosed() ? decltype(heads){} : heads;
        std::vector<Stroke> strokes;
        strokes.push_back(Stroke{.curve = std::move(curve), .heads = visible_heads});
        return strokes;
    };
    return curve ? make_stroke() : std::vector<Stroke>{};
}

auto heads_of(rasm_rhino_arrow_type start, rasm_rhino_arrow_type end) -> decltype(Stroke::heads) {
    return {ON_Arrowhead::ArrowTypeFromUnsigned(static_cast<unsigned int>(start)), ON_Arrowhead::ArrowTypeFromUnsigned(static_cast<unsigned int>(end))};
}

// --- [FILLS]

auto grade(const Reader& reader, rasm_rhino_range fill, ON_Hatch hatch) -> ON_Hatch {
    std::ranges::for_each(slice(reader.rows().gradients, fill).first(std::min(fill.count, 1U)), [&](const rasm_rhino_gradient& gradient) {
        const auto stops = simple_array_of(slice(reader.rows().stops, gradient.stops),
            [&](const rasm_rhino_stop& stop) { return ON_ColorStop{color_at(reader, stop.color_components, stop.color), evaluate(reader, stop.position)}; });
        const auto _ = stops.transform([&](const ON_SimpleArray<ON_ColorStop>& colors) {
            hatch.SetGradientType(static_cast<ON_GradientType>(gradient.type));
            hatch.SetGradientColors(colors);
            hatch.SetGradientEndPoints(place_of(reader, gradient.from), place_of(reader, gradient.to));
            hatch.SetGradientRepeat(evaluate(reader, gradient.repeat));
        });
    });
    return hatch;
}

auto fill_of(const Reader& reader, rasm_rhino_range fill, const ON_Plane& plane, std::span<const Stroke> loops) -> std::optional<ON_Hatch> {
    const ON_Xform local = ON_Xform::RotationTransformation(plane, ON_xy_plane);
    ON_Hatch hatch;
    hatch.SetPlane(plane);
    const bool complete = std::ranges::all_of(loops, [&](const Stroke& stroke) {
        std::unique_ptr<ON_Curve> flat{stroke.curve->DuplicateCurve()};
        const auto append = [&] {
            auto loop = std::make_unique<ON_HatchLoop>(flat.release(), hatch.LoopCount() == 0 ? ON_HatchLoop::ltOuter : ON_HatchLoop::ltInner);
            hatch.AddLoop(loop.release());
            return true;
        };
        return flat && flat->Transform(local) && flat->ChangeDimension(2) && append();
    });
    return complete && hatch.LoopCount() > 0 ? std::optional{grade(reader, fill, hatch)} : std::nullopt;
}

// --- [SHAPES]

auto normal_of(const rasm_rhino_shape& shape) noexcept -> CRhinoWidgetGeometry::eDrawNormal {
    const bool backward = magic_enum::enum_flags_test(shape.flags, rasm_rhino_shape_flags_normal_backward);
    return magic_enum::enum_flags_test(shape.flags, rasm_rhino_shape_flags_normal_forward) ? (backward ? CRhinoWidgetGeometry::dn_both : CRhinoWidgetGeometry::dn_forward)
                                                                                           : (backward ? CRhinoWidgetGeometry::dn_backward : CRhinoWidgetGeometry::dn_none);
}

auto record_shape(const rasm_rhino_shape& shape) -> std::vector<Stroke> {
    const Shape_source source;
    Recorder recorder{std::bit_cast<ON_Xform>(shape.unit)};
    CRhinoWidgetGeometry::CSweep sweep;
    sweep.angles = {.dHorzSweepSta = shape.sweep.horizontal.t0, .dHorzSweepEnd = shape.sweep.horizontal.t1, .dVertSweepSta = shape.sweep.vertical.t0, .dVertSweepEnd = shape.sweep.vertical.t1};
    sweep.iNumLat = shape.sweep.latitudes;
    sweep.iNumLon = shape.sweep.longitudes;
    sweep.iHighlightLatMod = shape.sweep.latitude_highlight;
    sweep.iHighlightLonMod = shape.sweep.longitude_highlight;
    const CRhinoWidgetGeometry::CSweep* const swept = identical(shape.sweep, rasm_rhino_sweep{}) ? nullptr : &sweep;
    const bool capped = magic_enum::enum_flags_test(shape.flags, rasm_rhino_shape_flags_capped);
    switch (shape.kind) {
    case rasm_rhino_shape_kind_box:
        source.AddBoxToDrawCache(recorder, ON_Xform::IdentityTransformation, ON_nil_uuid);
        break;
    case rasm_rhino_shape_kind_plane:
        source.AddPlaneToDrawCache(recorder, ON_Xform::IdentityTransformation, ON_nil_uuid, capped, normal_of(shape));
        break;
    case rasm_rhino_shape_kind_ellipsoid:
        source.AddEllipsoidToDrawCache(recorder, ON_Xform::IdentityTransformation, ON_nil_uuid, swept);
        break;
    case rasm_rhino_shape_kind_cylinder:
        source.AddCylinderToDrawCache(recorder, ON_Xform::IdentityTransformation, ON_nil_uuid, capped, swept);
        break;
    }
    return std::move(recorder).take();
}

// --- [BUILDS]

auto outlined(const Reader& reader, rasm_rhino_range fill, std::vector<Stroke> strokes) -> Primitive_cache {
    ON_Plane plane;
    std::optional<ON_Hatch> hatched = !strokes.empty() && strokes.front().curve->IsClosed() && strokes.front().curve->IsPlanar(&plane) ? fill_of(reader, fill, plane, strokes) : std::nullopt;
    return Primitive_cache{.strokes = std::move(strokes), .fill = std::move(hatched)};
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
    const auto shaded = [&](std::shared_ptr<const ON_Brep> form, CRhinoSubDDisplay subd) {
        const ON_wString& texture = text_of(reader.rows(), geometry.texture);
        ON_Material material;
        const auto image = texture.IsEmpty() ? std::nullopt : std::optional<const ON_wString&>{texture};
        std::ranges::for_each(image, [&](const ON_wString& path) {
            material.SetDiffuse(ON_Color::White);
            material.SetDisableLighting(true);
            material.AddTexture(static_cast<const wchar_t*>(path), ON_Texture::TYPE::bitmap_texture);
        });
        return Primitive_cache{.form = std::move(form), .subd = std::move(subd), .material = CDisplayPipelineMaterial{material}};
    };
    return reader.rows().geometries[geometry.geometry].visit(Overloaded{
        [&](const std::shared_ptr<const ON_Curve>& curve) { return outlined(reader, fill, stroke_of(std::unique_ptr<ON_Curve>{curve->DuplicateCurve()}, {})); },
        [&](const std::shared_ptr<const ON_Hatch>& hatch) {
            std::vector<Stroke> strokes = std::views::iota(0, hatch->LoopCount())
                                          | std::views::transform([&hatch](int loop) { return Stroke{.curve = std::unique_ptr<ON_Curve>{hatch->LoopCurve3d(loop)}}; })
                                          | std::ranges::to<std::vector>();
            std::erase_if(strokes, [](const Stroke& stroke) { return stroke.curve == nullptr; });
            return Primitive_cache{.strokes = std::move(strokes), .fill = grade(reader, fill, *hatch)};
        },
        [&](const std::shared_ptr<const ON_Mesh>&) { return shaded(nullptr, {}); },
        [&](const std::shared_ptr<const ON_Brep>& brep) { return shaded(brep, {}); },
        [&](const std::shared_ptr<const ON_Surface>& surface) { return shaded(std::shared_ptr<const ON_Brep>{surface->BrepForm()}, {}); },
        [&](const std::shared_ptr<const ON_SubD>& subd) { return shaded(nullptr, CRhinoSubDDisplay::Create(*subd)); },
        [](const std::shared_ptr<const ON_Annotation>& annotation) { return Primitive_cache{.annotation = decltype(Primitive_cache::annotation){annotation->Duplicate()}}; },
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
        std::optional<ON_Hatch> hatched = fill_of(reader, fill, plane, loops);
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
    std::vector<Run> runs;
    auto label_text = text.IsNotEmpty() ? std::optional{std::move(text)} : std::nullopt;
    std::ranges::for_each(label_text, [&](ON_wString& written) {
        runs.push_back(measure(std::move(written), reader.rows(), style, evaluate(reader, std::span{style.states}[reader.placement().state].font_size), reader.evaluation().dpi));
    });
    return Primitive_cache{.runs = std::move(runs)};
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
    switch (shape.kind) {
    case rasm_rhino_shape_kind_box:
        return sng_box;
    case rasm_rhino_shape_kind_plane:
        return normal_of(shape) == CRhinoWidgetGeometry::dn_none ? sng_plane_uv : sng_plane_uvw;
    case rasm_rhino_shape_kind_ellipsoid:
        return sng_sphere;
    case rasm_rhino_shape_kind_cylinder:
        return sng_cylinder;
    }
    unreachable_enumerator();
}

auto image_box_of(const Reader& reader, const rasm_rhino_image& image, const ON_Xform& screen) -> ON_BoundingBox {
    const ON_2dPoint at{screen * place_of(reader, image.at)};
    const ON_2dVector half = 0.5 * reader.evaluation().dpi * ON_2dVector{evaluate(reader, image.width), evaluate(reader, image.height)};
    return ON_BoundingBox{at - half, at + half};
}

auto curve_of(const Reader& reader, rasm_rhino_range places, int degree, rasm_rhino_path_flags flags) -> std::unique_ptr<ON_Curve> { return curve_through(places_of(reader, places), degree, flags); }

auto render_form(Primitive_cache& built, std::optional<const CRhinoDoc&> document) -> std::optional<const ON_Brep&> {
    const auto resolve = [&](const ON_Brep& source [[clang::lifetimebound]]) -> std::optional<const ON_Brep&> {
        const auto generated = [&] -> std::optional<const ON_Brep&> {
            const ON_MeshParameters& parameters = document ? document->Properties().RenderMeshParameters() : ON_MeshParameters::FastRenderMesh;
            const ON_SHA1_Hash key = parameters.GeometrySettingsHash();
            const auto prepare = [&] {
                auto form = meshed_form(source, parameters);
                built.filled.Reset();
                return Render_form{.form = std::move(form), .parameters = key};
            };
            return *(built.rendered && built.rendered->parameters == key ? *built.rendered : built.rendered.emplace(prepare())).form;
        };
        return built.rendered || std::ranges::any_of(source.m_F, needs_render_mesh) ? generated() : std::optional<const ON_Brep&>{source};
    };
    return borrowed(built.form.get()).and_then(resolve);
}

auto build(const Reader& reader, std::uint32_t primitive) -> void {
    Primitive_cache& held = reader.cache(primitive);
    const ON_SHA1_Hash digest = cache_digest_of(reader, primitive);
    const auto rebuilt = [&](const ON_SHA1_Hash& key) {
        Primitive_cache built = cache_of(reader, primitive);
        const auto nurbs = [](const ON_Curve& curve) -> std::optional<ON_NurbsCurve> {
            ON_NurbsCurve converted;
            return curve.GetNurbForm(converted) != 0 ? std::optional{std::move(converted)} : std::nullopt;
        };
        std::ranges::for_each(built.strokes, [&](Stroke& stroke) {
            stroke.nurbs = nurbs(*stroke.curve);
            stroke.bounds = stroke.curve->BoundingBox();
            const bool arrowed = std::ranges::any_of(stroke.heads, [](ON_Arrowhead::arrow_type head) { return head != ON_Arrowhead::arrow_type::None; });
            double length = 0.0;
            stroke.length = arrowed && stroke.curve->GetLength(&length) ? std::optional{length} : std::nullopt;
        });
        std::ranges::for_each(borrowed(built.form.get()), [&](const ON_Brep& form) { built.edges.assign_range(form.m_E | std::views::transform(nurbs) | std::views::join); });
        built.marks = std::move(held.marks);
        built.digest = key;
        held = std::move(built);
    };
    std::ranges::for_each(held.digest != digest ? std::optional{digest} : std::nullopt, rebuilt);
}

}
