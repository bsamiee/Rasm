#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <type_traits>
#include <utility>
#include <vector>

#include "rhino/display/drawing.h"
#include "rhino/display/drawing.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::display {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

using Classes = std::tuple<ON_Curve, ON_Hatch, ON_PointCloud, ON_Mesh, ON_Brep, ON_Extrusion, ON_SubD, ON_Annotation, ON_TextDot, ON_Light, ON_NurbsCage>;

using Ends = std::array<ON_Arrowhead::arrow_type, 2>;

using Record = auto (*)(const CRhinoWidgetGeometry& source, IRhWidgetDrawCache& cache, bool capped, CRhinoWidgetGeometry::eDrawNormal normal, std::optional<const CRhinoWidgetGeometry::CSweep&> sweep)
    -> void;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr Ends open_ends{ON_Arrowhead::arrow_type::None, ON_Arrowhead::arrow_type::None};

constexpr std::array<std::array<CRhinoWidgetGeometry::eDrawNormal, 2>, 2> normals{{
    {CRhinoWidgetGeometry::dn_none, CRhinoWidgetGeometry::dn_backward},
    {CRhinoWidgetGeometry::dn_forward, CRhinoWidgetGeometry::dn_both},
}};

static_assert(sizeof(RasmRhinoSweep) == sizeof(std::array<std::uint64_t, 6>));

// --- [MODELS] --------------------------------------------------------------------------

struct ShapeRow {
    std::array<eRhSnapGeom, 2> snaps;
    Record record;
};

struct Head {
    ON_Xform xform;
    double trim;
};

// --- [SERVICES] ------------------------------------------------------------------------

class ShapeSource final : public CRhinoWidgetGeometry {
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

    auto SetInterestObject(const UUID&) -> void override {}

    auto SnapTo(const CRhinoSnapContext&, CRhinoSnapEvent&, const ON_Xform&) const -> bool override { return false; }

    auto EVF(const wchar_t*, void*) -> void* override { return nullptr; }

    // --- [CURVES]

    auto AddArc(const ON_Arc& arc, const UUID&) -> void override { add(std::make_unique<ON_ArcCurve>(arc), ON_Arrowhead::arrow_type::None); }

    auto AddCircle(const ON_Circle& circle, const UUID&) -> void override { add(std::make_unique<ON_ArcCurve>(ON_Arc{circle, ON_2PI}), ON_Arrowhead::arrow_type::None); }

    auto AddEllipse(const ON_Ellipse& ellipse, const UUID&) -> void override {
        auto curve = std::make_unique<ON_NurbsCurve>();
        if (ellipse.GetNurbForm(*curve) != 0) {
            add(std::move(curve), ON_Arrowhead::arrow_type::None);
        }
    }

    auto AddLine(const ON_3dPoint& from, const ON_3dPoint& to, const UUID&) -> void override { add(std::make_unique<ON_LineCurve>(from, to), ON_Arrowhead::arrow_type::None); }

    auto AddArrow(const ON_3dPoint& from, const ON_3dPoint& to, const UUID&) -> void override { add(std::make_unique<ON_LineCurve>(from, to), ON_Arrowhead::DefaultArrowType()); }

    auto AddDottedLine(const ON_3dPoint& from, const ON_3dPoint& to, const UUID&) -> void override { add(std::make_unique<ON_LineCurve>(from, to), ON_Arrowhead::arrow_type::None); }

    auto AddClippingPlane(ON_3dPoint corner_a, ON_3dPoint corner_b, ON_3dPoint corner_c, ON_3dPoint corner_d, const UUID&) -> void override {
        ON_3dPointArray corners;
        assign_range(corners, std::array{corner_a, corner_b, corner_c, corner_d, corner_a});
        add(std::make_unique<ON_PolylineCurve>(corners), ON_Arrowhead::arrow_type::None);
    }

    auto AddObject(CRhWidgetGeometryCustomObjectRef&, const UUID&) -> void override {}

    auto AddText(const wchar_t*, const ON_Plane&, double, const ON_Font*, const ON_UUID&) -> void override {}

    // --- [TEXTURES]

    auto AddTexture(const ON_Plane&, ON_Interval, ON_Interval, const ON_Texture&, const ON_UUID&, double) -> void override {}

    auto AddTexture(const ON_Sphere&, double, double, double, double, const ON_Texture&, const ON_UUID&, double) -> void override {}

    auto AddTexture(const ON_Cylinder&, double, double, const ON_Texture&, const ON_UUID&, double) -> void override {}

    auto AddTextureCap(const ON_Cylinder&, bool, const ON_Texture&, const ON_UUID&, double) -> void override {}

    // --- [STROKES]

    auto take() && -> std::vector<Stroke> { return std::move(strokes_); }

private:
    auto add(std::unique_ptr<ON_Curve> curve, ON_Arrowhead::arrow_type head) -> void {
        strokes_.push_back(Stroke{.curve = std::move(curve), .cache = {}, .color = attribute_.m_col, .heads = {ON_Arrowhead::arrow_type::None, head}});
    }

    CRhWidgetDrawAttr attribute_ = [] {
        CRhWidgetDrawAttr seeded;
        seeded.m_col = ON_Color::UnsetColor;
        return seeded;
    }();
    std::vector<Stroke> strokes_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [VALUES]

auto part_of(const Rows& rows, std::uint32_t primitive) noexcept -> std::uint32_t {
    const auto owner = std::ranges::find_if(rows.parts, [primitive](const RasmRhinoPart& part) noexcept { return primitive - part.primitives.first < part.primitives.count; });
    return static_cast<std::uint32_t>(std::ranges::distance(rows.parts.begin(), owner));
}

auto scalars_in(const Rows& rows [[clang::lifetimebound]], RasmRhinoRange range) noexcept -> std::span<const RasmRhinoScalar> { return std::span{rows.scalars}.subspan(range.first, range.count); }

auto place_of(const List& list, Evaluation& evaluation, std::uint32_t part, const RasmRhinoPlace& place) noexcept -> ON_3dPoint {
    return {evaluate(list, evaluation, part, place.x), evaluate(list, evaluation, part, place.y), evaluate(list, evaluation, part, place.z)};
}

auto places_of(const List& list, Evaluation& evaluation, std::uint32_t part, RasmRhinoRange places) -> ON_3dPointArray {
    const std::span<const RasmRhinoScalar> scalars = scalars_in(list.rows, places);
    ON_3dPointArray points;
    assign_range(points, std::views::iota(0UZ, scalars.size() / 3U), [&](std::size_t at) {
        return ON_3dPoint{evaluate(list, evaluation, part, scalars[3U * at]), evaluate(list, evaluation, part, scalars[(3U * at) + 1U]), evaluate(list, evaluation, part, scalars[(3U * at) + 2U])};
    });
    return points;
}

auto samples_of(const List& list, Evaluation& evaluation, std::uint32_t part, const RasmRhinoPath& path) -> ON_3dPointArray {
    const std::span<const RasmRhinoScalar> samples = scalars_in(list.rows, path.samples);
    const std::span<const RasmRhinoScalar> spans = scalars_in(list.rows, path.spans);
    const auto value = [&](const RasmRhinoScalar& scalar) noexcept { return evaluate(list, evaluation, part, scalar); };
    const double last = static_cast<double>(std::max(samples.size(), 2UZ) - 1U);
    ON_3dPointArray points;
    assign_range(points, std::views::iota(0UZ, samples.size()), [&](std::size_t at) {
        return ON_3dPoint{std::lerp(value(spans[0]), value(spans[1]), static_cast<double>(at) / last), std::lerp(value(spans[2]), value(spans[3]), value(samples[at])), 0.0};
    });
    return points;
}

auto document_of(const Evaluation& evaluation) -> std::optional<const CRhinoDoc&> {
    const CRhinoViewport* const viewport = CRhinoViewport::FromRuntimeSerialNumber(evaluation.viewport);
    const CRhinoView* const view = viewport == nullptr ? nullptr : viewport->ParentView();
    const CRhinoDoc* const document = view == nullptr ? nullptr : view->GetDocument();
    return document == nullptr ? std::nullopt : std::optional<const CRhinoDoc&>{*document};
}

auto object_of(std::optional<const CRhinoDoc&> document, const RasmRhinoUuid& id) -> std::optional<const CRhinoObject&> {
    const CRhinoObject* const object = document ? CRhinoObject::FromId(document->RuntimeSerialNumber(), std::bit_cast<ON_UUID>(id)) : nullptr;
    return object == nullptr ? std::nullopt : std::optional<const CRhinoObject&>{*object};
}

// --- [DIGESTS]

auto crc_of(ON__UINT32 crc, double value) noexcept -> ON__UINT32 { return ON_CRC32(crc, sizeof value, &value); }

auto digest_of(const List& list, Evaluation& evaluation, std::uint32_t part, std::uint32_t primitive) -> std::uint64_t {
    const Rows& rows = list.rows;
    const RasmRhinoPrimitive& row = rows.primitives[primitive];
    const auto read = [&](ON__UINT32 crc, const RasmRhinoScalar& scalar) noexcept { return crc_of(crc, evaluate(list, evaluation, part, scalar)); };
    const auto run = [&](ON__UINT32 crc, RasmRhinoRange range) noexcept { return std::ranges::fold_left(scalars_in(rows, range), crc, read); };
    const auto place = [&](ON__UINT32 crc, const RasmRhinoPlace& at) noexcept { return read(read(read(crc, at.x), at.y), at.z); };
    const ON__UINT32 filled =
        std::ranges::fold_left(std::span{rows.gradients}.subspan(row.fill.first, row.fill.count), crc_of(0U, static_cast<double>(row.kind)), [&](ON__UINT32 crc, const RasmRhinoGradient& gradient) {
            return std::ranges::fold_left(std::span{rows.stops}.subspan(gradient.stops.first, gradient.stops.count),
                                          read(place(place(crc, gradient.from), gradient.to), gradient.repeat),
                                          [&](ON__UINT32 held, const RasmRhinoStop& stop) { return run(read(held, stop.position), stop.color_components); });
        });
    const ON__UINT32 crc = [&] {
        switch (row.kind) {
        case RasmRhinoPrimitiveKindGeometry:
        case RasmRhinoPrimitiveKindShape:
        case RasmRhinoPrimitiveKindObject:
            return filled;
        case RasmRhinoPrimitiveKindPoint:
            return place(filled, row.data.point);
        case RasmRhinoPrimitiveKindImage:
            return place(filled, row.data.image.at);
        case RasmRhinoPrimitiveKindSector:
            return read(read(read(read(filled, row.data.sector.inner), row.data.sector.outer), row.data.sector.from), row.data.sector.to);
        case RasmRhinoPrimitiveKindPath:
            return run(run(run(filled, row.data.path.places), row.data.path.samples), row.data.path.spans);
        case RasmRhinoPrimitiveKindRuler: {
            const RasmRhinoRail& rail = rows.rails[row.data.ruler.rail];
            return run(read(read(read(read(filled, row.data.ruler.drawn_from), row.data.ruler.drawn_to), rail.from), rail.to), rail.places);
        }
        case RasmRhinoPrimitiveKindLabel: {
            const RasmRhinoStyleState state = evaluation.placements[part].state;
            return std::ranges::fold_left(
                std::span{rows.readings}.subspan(row.data.label.readings.first, row.data.label.readings.count),
                read(crc_of(crc_of(filled, static_cast<double>(state)), evaluation.dpi), std::span{style_of(list, evaluation, rows.parts[part].style).states}[state].font_size),
                [&](ON__UINT32 held, const RasmRhinoReadingRun& reading) { return read(held, reading.value); });
        }
        }
        __builtin_verbose_trap("rasm-rhino", "an enumeration value past its cases reached a display list switch");
    }();
    return (std::uint64_t{list.revision} << 32U) | crc;
}

// --- [CURVES]

auto curve_through(ON_3dPointArray points, int degree, RasmRhinoPathFlags flags) -> std::unique_ptr<ON_Curve> {
    const bool closed = has_flag(flags, RasmRhinoPathFlagBitsClosed);
    const int count = points.Count();
    if (count < 2) {
        return nullptr;
    }
    if (degree <= 1) {
        const ON_3dPoint first = points[0];
        if (closed) {
            points.Append(first);
        }
        return std::make_unique<ON_PolylineCurve>(points);
    }
    if (has_flag(flags, RasmRhinoPathFlagBitsInterpolated)) {
        return std::unique_ptr<ON_Curve>{RhinoInterpCurve(degree, points, nullptr, nullptr, closed ? 3 : 0)};
    }
    const int order = std::min(degree + 1, count);
    auto curve = std::make_unique<ON_NurbsCurve>();
    const bool made = closed ? curve->CreatePeriodicUniformNurbs(3, order, count, points.Array()) : curve->CreateClampedUniformNurbs(3, order, count, points.Array());
    return made ? std::unique_ptr<ON_Curve>{std::move(curve)} : nullptr;
}

auto stroke_of(std::unique_ptr<ON_Curve> curve, Ends heads) -> std::vector<Stroke> {
    std::vector<Stroke> strokes;
    if (curve) {
        const bool open = !curve->IsClosed();
        strokes.push_back(Stroke{.curve = std::move(curve), .cache = {}, .color = ON_Color::UnsetColor, .heads = open ? heads : open_ends});
    }
    return strokes;
}

auto heads_of(RasmRhinoArrowType start, RasmRhinoArrowType end) -> Ends {
    return {ON_Arrowhead::ArrowTypeFromUnsigned(static_cast<unsigned int>(start)), ON_Arrowhead::ArrowTypeFromUnsigned(static_cast<unsigned int>(end))};
}

// --- [FILLS]

auto fill_of(const ON_Plane& plane, std::span<const Stroke> loops) -> std::optional<ON_Hatch> {
    ON_SimpleArray<const ON_Curve*> curves = simple_array_of(loops, [](const Stroke& stroke) -> const ON_Curve* { return stroke.curve.get(); });
    ON_Hatch hatch;
    hatch.SetPlane(plane);
    return !loops.empty() && hatch.ReplaceLoops(curves) ? std::optional{hatch} : std::nullopt;
}

auto boundary_fill_of(std::span<const Stroke> strokes) -> std::optional<ON_Hatch> {
    ON_Plane plane;
    return !strokes.empty() && strokes.front().curve->IsClosed() && strokes.front().curve->IsPlanar(&plane) ? fill_of(plane, strokes) : std::nullopt;
}

auto grade(const List& list, Evaluation& evaluation, std::uint32_t part, RasmRhinoRange fills, ON_Hatch hatch) -> ON_Hatch {
    return std::ranges::fold_left(std::span{list.rows.gradients}.subspan(fills.first, fills.count), std::move(hatch), [&](ON_Hatch held, const RasmRhinoGradient& gradient) {
        const ON_SimpleArray<ON_ColorStop> stops = simple_array_of(std::span{list.rows.stops}.subspan(gradient.stops.first, gradient.stops.count), [&](const RasmRhinoStop& stop) {
            return ON_ColorStop{paint_of(list, evaluation, part, RasmRhinoPaint{.at = {}, .stops = {}, .color_components = stop.color_components, .color = stop.color}),
                                evaluate(list, evaluation, part, stop.position)};
        });
        held.SetGradientType(static_cast<ON_GradientType>(gradient.type));
        held.SetGradientColors(stops);
        held.SetGradientEndPoints(place_of(list, evaluation, part, gradient.from), place_of(list, evaluation, part, gradient.to));
        held.SetGradientRepeat(evaluate(list, evaluation, part, gradient.repeat));
        return held;
    });
}

auto material_of(const ON_wString& texture) -> CDisplayPipelineMaterial {
    ON_Material material;
    if (!texture.IsEmpty()) {
        material.SetDiffuse(ON_Color::White);
        material.SetDisableLighting(true);
        material.AddTexture(static_cast<const wchar_t*>(texture), ON_Texture::TYPE::bitmap_texture);
    }
    return CDisplayPipelineMaterial{material};
}

// --- [SHAPES]

constexpr auto shape_of(RasmRhinoShapeKind kind) noexcept -> ShapeRow {
    switch (kind) {
    case RasmRhinoShapeKindBox:
        return {.snaps = {sng_box, sng_box},
                .record = [](const CRhinoWidgetGeometry& source, IRhWidgetDrawCache& cache, bool, CRhinoWidgetGeometry::eDrawNormal, std::optional<const CRhinoWidgetGeometry::CSweep&>) {
                    source.AddBoxToDrawCache(cache, ON_Xform::IdentityTransformation, ON_nil_uuid);
                }};
    case RasmRhinoShapeKindPlane:
        return {.snaps = {sng_plane_uv, sng_plane_uvw},
                .record = [](const CRhinoWidgetGeometry& source, IRhWidgetDrawCache& cache, bool capped, CRhinoWidgetGeometry::eDrawNormal normal, std::optional<const CRhinoWidgetGeometry::CSweep&>) {
                    source.AddPlaneToDrawCache(cache, ON_Xform::IdentityTransformation, ON_nil_uuid, capped, normal);
                }};
    case RasmRhinoShapeKindEllipsoid:
        return {.snaps = {sng_sphere, sng_sphere},
                .record = [](const CRhinoWidgetGeometry& source, IRhWidgetDrawCache& cache, bool, CRhinoWidgetGeometry::eDrawNormal, std::optional<const CRhinoWidgetGeometry::CSweep&> sweep) {
                    source.AddEllipsoidToDrawCache(cache, ON_Xform::IdentityTransformation, ON_nil_uuid, sweep ? &*sweep : nullptr);
                }};
    case RasmRhinoShapeKindCylinder:
        return {.snaps = {sng_cylinder, sng_cylinder},
                .record = [](const CRhinoWidgetGeometry& source, IRhWidgetDrawCache& cache, bool capped, CRhinoWidgetGeometry::eDrawNormal, std::optional<const CRhinoWidgetGeometry::CSweep&> sweep) {
                    source.AddCylinderToDrawCache(cache, ON_Xform::IdentityTransformation, ON_nil_uuid, capped, sweep ? &*sweep : nullptr);
                }};
    }
    __builtin_verbose_trap("rasm-rhino", "an enumeration value past its cases reached a display list switch");
}

auto normal_of(const RasmRhinoShape& shape) noexcept -> CRhinoWidgetGeometry::eDrawNormal {
    return normals[has_flag(shape.flags, RasmRhinoShapeFlagBitsNormalForward) ? 1U : 0U][has_flag(shape.flags, RasmRhinoShapeFlagBitsNormalBackward) ? 1U : 0U];
}

auto sweep_of(const RasmRhinoSweep& face) -> std::optional<CRhinoWidgetGeometry::CSweep> {
    if (std::bit_cast<std::array<std::uint64_t, 6>>(face) == std::array<std::uint64_t, 6>{}) {
        return std::nullopt;
    }
    CRhinoWidgetGeometry::CSweep sweep;
    sweep.angles = {.dHorzSweepSta = face.horizontal.t0, .dHorzSweepEnd = face.horizontal.t1, .dVertSweepSta = face.vertical.t0, .dVertSweepEnd = face.vertical.t1};
    sweep.iNumLat = face.latitudes;
    sweep.iNumLon = face.longitudes;
    sweep.iHighlightLatMod = face.latitude_highlight;
    sweep.iHighlightLonMod = face.longitude_highlight;
    return sweep;
}

auto place_stroke(Stroke stroke, const ON_Xform& unit, bool similar) -> Stroke {
    std::unique_ptr<ON_Curve> curve = similar ? std::move(stroke.curve) : std::unique_ptr<ON_Curve>{stroke.curve->NurbsCurve()};
    return Stroke{.curve = curve && curve->Transform(unit) ? std::move(curve) : nullptr, .cache = {}, .color = stroke.color, .heads = stroke.heads};
}

auto record_shape(const RasmRhinoShape& shape) -> std::vector<Stroke> {
    const ShapeSource source;
    Recorder recorder;
    const std::optional<CRhinoWidgetGeometry::CSweep> sweep = sweep_of(shape.sweep);
    shape_of(shape.kind)
        .record(source, recorder, has_flag(shape.flags, RasmRhinoShapeFlagBitsCapped), normal_of(shape), sweep ? std::optional<const CRhinoWidgetGeometry::CSweep&>{*sweep} : std::nullopt);
    const ON_Xform unit = std::bit_cast<ON_Xform>(shape.unit);
    std::vector<Stroke> strokes = std::move(recorder).take() | std::views::as_rvalue
                                  | std::views::transform([&unit, similar = unit.IsSimilarity() != 0](Stroke stroke) { return place_stroke(std::move(stroke), unit, similar); })
                                  | std::ranges::to<std::vector>();
    std::erase_if(strokes, [](const Stroke& stroke) { return stroke.curve == nullptr; });
    return strokes;
}

// --- [PICKING]

auto nearer(std::optional<double> nearest, std::optional<double> hit) noexcept -> std::optional<double> { return !hit ? nearest : !nearest ? hit : std::optional{std::min(*nearest, *hit)}; }

auto curve_hit(const CRhinoPickContext& context, const ON_Curve& curve) -> std::optional<double> {
    ON_NurbsCurve nurbs;
    double parameter = 0.0;
    double depth = 0.0;
    double distance = 0.0;
    return curve.GetNurbForm(nurbs) != 0 && context.PickNurbsCurve(nurbs, &parameter, &depth, &distance) ? std::optional{distance} : std::nullopt;
}

auto point_hit(const CRhinoPickContext& context, const ON_3dPoint& point) -> std::optional<double> {
    double depth = 0.0;
    double distance = 0.0;
    return context.PickPoint(point, &depth, &distance) ? std::optional{distance} : std::nullopt;
}

auto pick_context_of(const CRhinoViewport& viewport, ON_2dPoint pointer, double radius, const Placement& placement) -> std::optional<CRhinoPickContext> {
    const auto pixel = [](double coordinate) { return static_cast<int>(std::lround(coordinate)); };
    CRhinoPickContext context;
    ON_Xform pick;
    if (!viewport.GetPickXform(ON_4iRect{pixel(pointer.x - radius), pixel(pointer.y - radius), pixel(pointer.x + radius), pixel(pointer.y + radius)}, pick)
        || !context.m_pick_region.SetObjectToClipTransformation(pick * placement.sized) || !viewport.VP().GetFrustumLine(pointer.x, pointer.y, context.m_pick_line)) {
        return std::nullopt;
    }
    context.m_view = viewport.ParentView();
    context.m_bSetClippingPlanes = false;
    context.m_pick_line.Transform(placement.inverse);
    context.m_model_xform = placement.sized;
    context.m_bModelXformIsIdentity = placement.sized.IsIdentity();
    context.m_model_xform_det = placement.sized.Determinant();
    return context;
}

auto inside_fill(const CRhinoPickContext& context, const Built& built) -> bool {
    double along = 0.0;
    if (!built.fill || built.strokes.empty() || !ON_Intersect(context.m_pick_line, built.fill->Plane(), &along)) {
        return false;
    }
    const ON_3dPoint point = context.m_pick_line.PointAt(along);
    const auto inside = [&](const Stroke& stroke) { return RhinoPointInPlanarClosedCurve(point, *stroke.curve, built.fill->Plane(), ON_ZERO_TOLERANCE) == 1; };
    return inside(built.strokes.front()) && std::ranges::none_of(built.strokes | std::views::drop(1), inside);
}

// --- [CLASSES]

template <typename Result, typename Visit>
auto dispatch(const ON_Geometry& geometry, Result otherwise, Visit apply) -> Result {
    return []<typename... Class>(const ON_Geometry& held, Result fallback, Visit& visit, std::type_identity<std::tuple<Class...>>) {
        std::optional<Result> found;
        const auto take = [&]<typename Kind>(std::type_identity<Kind>) {
            const Kind* const typed = Kind::Cast(&held);
            if (typed != nullptr) {
                found.emplace(std::invoke(visit, *typed));
            }
            return typed != nullptr;
        };
        static_cast<void>((take(std::type_identity<Class>{}) || ...));
        return found ? *std::move(found) : std::move(fallback);
    }(geometry, std::move(otherwise), apply, std::type_identity<Classes>{});
}

struct BuildVisit {
    const List& list;
    Evaluation& evaluation;
    std::uint32_t part;
    const RasmRhinoPrimitive& row;

    auto operator()(const ON_Curve& curve) const -> Built {
        std::vector<Stroke> strokes = stroke_of(std::unique_ptr<ON_Curve>{curve.DuplicateCurve()}, open_ends);
        std::optional<ON_Hatch> fill = boundary_fill_of(strokes).transform([this](ON_Hatch hatch) { return grade(list, evaluation, part, row.fill, std::move(hatch)); });
        return Built{.strokes = std::move(strokes), .runs = {}, .fill = std::move(fill), .body = nullptr, .material = std::nullopt, .filled = {}, .wires = {}, .digest = 0U};
    }

    auto operator()(const ON_Hatch& hatch) const -> Built {
        std::vector<Stroke> strokes =
            std::views::iota(0, hatch.LoopCount())
            | std::views::transform([&hatch](int loop) { return Stroke{.curve = std::unique_ptr<ON_Curve>{hatch.LoopCurve3d(loop)}, .cache = {}, .color = ON_Color::UnsetColor, .heads = open_ends}; })
            | std::ranges::to<std::vector>();
        std::erase_if(strokes, [](const Stroke& stroke) { return stroke.curve == nullptr; });
        return Built{
            .strokes = std::move(strokes), .runs = {}, .fill = grade(list, evaluation, part, row.fill, hatch), .body = nullptr, .material = std::nullopt, .filled = {}, .wires = {}, .digest = 0U};
    }

    auto operator()(const ON_Mesh&) const -> Built { return shaded(material_of(text_of(list.rows, row.data.geometry.texture)), nullptr); }

    auto operator()(const ON_Brep&) const -> Built { return shaded(material_of(ON_wString::EmptyString), nullptr); }

    auto operator()(const ON_Extrusion& extrusion) const -> Built { return shaded(material_of(ON_wString::EmptyString), std::unique_ptr<ON_Geometry>{extrusion.BrepForm()}); }

    auto operator()(const ON_SubD&) const -> Built { return shaded(material_of(ON_wString::EmptyString), nullptr); }

    auto operator()(const ON_Annotation& annotation) const -> Built { return shaded(std::nullopt, std::unique_ptr<ON_Geometry>{annotation.Duplicate()}); }

    auto operator()(const ON_PointCloud&) const -> Built { return Built{}; }

    auto operator()(const ON_TextDot&) const -> Built { return Built{}; }

    auto operator()(const ON_Light&) const -> Built { return Built{}; }

    auto operator()(const ON_NurbsCage&) const -> Built { return Built{}; }

    static auto shaded(std::optional<CDisplayPipelineMaterial> material, std::unique_ptr<ON_Geometry> body) -> Built {
        return Built{.strokes = {}, .runs = {}, .fill = std::nullopt, .body = std::move(body), .material = std::move(material), .filled = {}, .wires = {}, .digest = 0U};
    }
};

struct DrawVisit {
    CRhinoDisplayPipeline& pipeline;
    Built& built;
    const Look& look;
    ON_Color fill;
    ON_Color stroke;
    ON_Color ink;
    bool similar;

    auto operator()(const ON_Curve&) const -> bool { return true; }

    auto operator()(const ON_Hatch&) const -> bool { return true; }

    auto operator()(const ON_PointCloud& cloud) const -> bool {
        if (const std::expected<ERhinoPointStyle, Refusal> style = point_styles.decode(look.row.get().point_style); style && visible(stroke)) {
            pipeline.DrawPointCloud(cloud, static_cast<float>(look.extent) * pipeline.DpiScale(), *style, stroke, &built.wires);
        }
        return true;
    }

    auto operator()(const ON_Mesh& mesh) const -> bool {
        if (shades()) {
            const std::array<const ON_Mesh*, 1> meshes{&mesh};
            const std::array<CRhinoCacheHandle*, 1> caches{&built.filled};
            pipeline.DrawShadedMeshes(meshes.data(), 1, &*built.material, caches.data());
        }
        if (visible(stroke)) {
            pipeline.DrawWireframeMesh(mesh, stroke, &built.wires);
        }
        return true;
    }

    auto operator()(const ON_Brep& brep) const -> bool {
        if (shades()) {
            pipeline.DrawShadedBrep(&brep, &*built.material, &built.filled);
        }
        if (visible(stroke)) {
            pipeline.DrawBrep(&brep, stroke, 1, false, &built.wires);
        }
        return true;
    }

    auto operator()(const ON_Extrusion& extrusion) const -> bool {
        if (const ON_Brep* const form = ON_Brep::Cast(built.body.get()); form != nullptr && shades()) {
            pipeline.DrawShadedBrep(form, &*built.material, &built.filled);
        }
        if (visible(stroke)) {
            pipeline.DrawExtrusion(extrusion, stroke, 1, false, &built.wires);
        }
        return true;
    }

    auto operator()(const ON_SubD& subd) const -> bool {
        CRhinoSubDDisplayAttributes attributes;
        attributes.m_bDrawEdges = visible(stroke);
        attributes.m_bDrawSurface = shades();
        attributes.SetMaterialOverride(&*built.material);
        pipeline.PushObjectColor(stroke);
        pipeline.DrawSubD(CRhinoSubDDisplay::Create(subd), attributes);
        pipeline.PopObjectColor();
        return true;
    }

    auto operator()(const ON_Annotation&) const -> bool {
        if (ON_Annotation* const copy = ON_Annotation::Cast(built.body.get()); copy != nullptr && visible(ink)) {
            pipeline.DrawAnnotation(*copy, ink, nullptr, &built.filled);
        }
        return true;
    }

    auto operator()(const ON_TextDot& dot) const -> bool {
        pipeline.DrawDot(dot, fill, ink, stroke, &built.filled);
        return true;
    }

    auto operator()(const ON_Light& light) const -> bool {
        pipeline.DrawLight(light, stroke);
        return true;
    }

    auto operator()(const ON_NurbsCage& cage) const -> bool {
        pipeline.PushObjectColor(stroke);
        pipeline.DrawNurbsCage(cage, 1);
        pipeline.PopObjectColor();
        return true;
    }

    auto shades() const -> bool {
        const bool textured = built.material && built.material->m_FrontMaterial.m_textures.Count() > 0;
        if (!built.material || !visible(fill) || (textured && !similar)) {
            return false;
        }
        built.material->m_FrontMaterial.SetDiffuse(textured ? ON_Color::White : ON_Color{fill.Red(), fill.Green(), fill.Blue()});
        built.material->m_FrontMaterial.SetTransparency(fill.FractionAlpha());
        return true;
    }
};

struct PickVisit {
    const CRhinoPickContext& context;
    const Built& built;

    auto operator()(const ON_Curve&) const -> std::optional<double> { return std::nullopt; }

    auto operator()(const ON_Hatch&) const -> std::optional<double> { return std::nullopt; }

    auto operator()(const ON_PointCloud& cloud) const -> std::optional<double> {
        int index = 0;
        double depth = 0.0;
        double distance = 0.0;
        return context.PickPointCloud(cloud.m_P.Count(), cloud.m_P.Array(), &index, &depth, &distance) ? std::optional{distance} : std::nullopt;
    }

    auto operator()(const ON_Mesh& mesh) const -> std::optional<double> {
        double depth = 0.0;
        double distance = 0.0;
        return context.PickMesh(&mesh, 1, nullptr, nullptr, nullptr, &depth, &distance, nullptr, nullptr) ? std::optional{distance} : std::nullopt;
    }

    auto operator()(const ON_Brep& brep) const -> std::optional<double> {
        return std::ranges::fold_left(
            std::views::iota(0, brep.m_E.Count()), std::optional<double>{}, [this, &brep](std::optional<double> nearest, int edge) { return nearer(nearest, curve_hit(context, brep.m_E[edge])); });
    }

    auto operator()(const ON_Extrusion&) const -> std::optional<double> {
        const ON_Brep* const form = ON_Brep::Cast(built.body.get());
        return form == nullptr ? std::nullopt : (*this)(*form);
    }

    auto operator()(const ON_SubD& subd) const -> std::optional<double> {
        ON_SimpleArray<ON_SubDComponentPoint> points;
        const unsigned int hits = context.PickSubD(ON_SubDMeshFragmentIterator{subd}, CRhinoSubDPickSettings::Defaults, points);
        return std::ranges::fold_left(std::views::iota(0U, hits), std::optional<double>{}, [&points](std::optional<double> nearest, unsigned int at) {
            return nearer(nearest, points[static_cast<int>(at)].m_pick_point.m_distance);
        });
    }

    auto operator()(const ON_Annotation& annotation) const -> std::optional<double> { return context.PickBox(annotation.BoundingBox()) ? std::optional{0.0} : std::nullopt; }

    auto operator()(const ON_TextDot& dot) const -> std::optional<double> { return point_hit(context, dot.CenterPoint()); }

    auto operator()(const ON_Light& light) const -> std::optional<double> {
        ON_3dPoint point;
        double depth = 0.0;
        double distance = 0.0;
        return context.PickLight(light, point, &depth, &distance) ? std::optional{distance} : std::nullopt;
    }

    auto operator()(const ON_NurbsCage& cage) const -> std::optional<double> {
        const std::array<int, 3> counts{cage.CVCount(0), cage.CVCount(1), cage.CVCount(2)};
        const auto vertex = [&cage](const std::array<int, 3>& index) {
            ON_3dPoint point;
            return cage.GetCV(index[0], index[1], index[2], point) ? point : ON_3dPoint::UnsetPoint;
        };
        return std::ranges::fold_left(std::views::iota(0, cage.CVCount() * 3), std::optional<double>{}, [&](std::optional<double> nearest, int edge) {
            const int at = edge / 3;
            const auto axis = static_cast<std::size_t>(edge % 3);
            const std::array<int, 3> from{at / (counts[1] * counts[2]), (at / counts[2]) % counts[1], at % counts[2]};
            std::array<int, 3> to = from;
            to[axis] += 1;
            double parameter = 0.0;
            double depth = 0.0;
            double distance = 0.0;
            return to[axis] < counts[axis] && context.PickLine(ON_Line{vertex(from), vertex(to)}, &parameter, &depth, &distance) ? nearer(nearest, distance) : nearest;
        });
    }
};

// --- [BUILDS]

auto build_sector(const List& list, Evaluation& evaluation, std::uint32_t part, const RasmRhinoPrimitive& row) -> Built {
    const RasmRhinoSector& sector = row.data.sector;
    const double inner = evaluate(list, evaluation, part, sector.inner);
    const double outer = evaluate(list, evaluation, part, sector.outer);
    const double from = evaluate(list, evaluation, part, sector.from);
    const double to = evaluate(list, evaluation, part, sector.to);
    const std::expected<ON_Plane, Refusal> plane = plane_of(sector.plane);
    const bool full = std::abs(to - from) >= ON_2PI - ON_ZERO_TOLERANCE;
    const ON_Interval angles{std::min(from, to), full ? std::min(from, to) + ON_2PI : std::max(from, to)};
    const auto arc_at = [&](double radius) { return std::make_unique<ON_ArcCurve>(ON_Arc{ON_Circle{*plane, radius}, angles}); };
    if (!plane || outer <= 0.0) {
        return Built{};
    }
    if (std::abs(outer - inner) <= ON_ZERO_TOLERANCE * std::max(1.0, outer)) {
        std::unique_ptr<ON_Curve> arc = arc_at(outer);
        if (from > to) {
            arc->Reverse();
        }
        return Built{.strokes = stroke_of(std::move(arc), heads_of(sector.start_arrow, sector.end_arrow)),
                     .runs = {},
                     .fill = std::nullopt,
                     .body = nullptr,
                     .material = std::nullopt,
                     .filled = {},
                     .wires = {},
                     .digest = 0U};
    }
    std::vector<Stroke> loops;
    if (full) {
        loops.push_back(Stroke{.curve = arc_at(outer), .cache = {}, .color = ON_Color::UnsetColor, .heads = open_ends});
        if (inner > 0.0) {
            loops.push_back(Stroke{.curve = arc_at(inner), .cache = {}, .color = ON_Color::UnsetColor, .heads = open_ends});
        }
    } else {
        std::unique_ptr<ON_ArcCurve> rim = arc_at(outer);
        const ON_3dPoint rim_start = rim->PointAtStart();
        const ON_3dPoint rim_end = rim->PointAtEnd();
        auto boundary = std::make_unique<ON_PolyCurve>();
        boundary->Append(rim.release());
        if (inner > 0.0) {
            std::unique_ptr<ON_ArcCurve> hub = arc_at(inner);
            const ON_3dPoint hub_start = hub->PointAtStart();
            const ON_3dPoint hub_end = hub->PointAtEnd();
            hub->Reverse();
            boundary->Append(std::make_unique<ON_LineCurve>(rim_end, hub_end).release());
            boundary->Append(hub.release());
            boundary->Append(std::make_unique<ON_LineCurve>(hub_start, rim_start).release());
        } else {
            boundary->Append(std::make_unique<ON_LineCurve>(rim_end, plane->origin).release());
            boundary->Append(std::make_unique<ON_LineCurve>(plane->origin, rim_start).release());
        }
        loops.push_back(Stroke{.curve = std::move(boundary), .cache = {}, .color = ON_Color::UnsetColor, .heads = open_ends});
    }
    std::optional<ON_Hatch> fill = fill_of(*plane, loops).transform([&](ON_Hatch hatch) { return grade(list, evaluation, part, row.fill, std::move(hatch)); });
    return Built{.strokes = std::move(loops), .runs = {}, .fill = std::move(fill), .body = nullptr, .material = std::nullopt, .filled = {}, .wires = {}, .digest = 0U};
}

auto build_path(const List& list, Evaluation& evaluation, std::uint32_t part, const RasmRhinoPrimitive& row) -> Built {
    const RasmRhinoPath& path = row.data.path;
    std::unique_ptr<ON_Curve> curve =
        path.places.count > 0U ? curve_of(list, evaluation, part, path.places, path.degree, path.flags) : curve_through(samples_of(list, evaluation, part, path), path.degree, path.flags);
    std::vector<Stroke> strokes = stroke_of(std::move(curve), heads_of(path.start_arrow, path.end_arrow));
    std::optional<ON_Hatch> fill = boundary_fill_of(strokes).transform([&](ON_Hatch hatch) { return grade(list, evaluation, part, row.fill, std::move(hatch)); });
    return Built{.strokes = std::move(strokes), .runs = {}, .fill = std::move(fill), .body = nullptr, .material = std::nullopt, .filled = {}, .wires = {}, .digest = 0U};
}

auto build_ruler(const List& list, Evaluation& evaluation, std::uint32_t part, const RasmRhinoPrimitive& row) -> Built {
    const RasmRhinoRuler& ruler = row.data.ruler;
    const RasmRhinoRail& rail = list.rows.rails[ruler.rail];
    std::unique_ptr<ON_Curve> curve = rail.places.count != 0U ? curve_of(list, evaluation, part, rail.places, rail.degree, 0U)
                                                              : std::unique_ptr<ON_Curve>{ON_Curve::Cast(list.rows.geometries[rail.geometry].get())->DuplicateCurve()};
    const std::array<double, 2> values{evaluate(list, evaluation, part, ruler.drawn_from), evaluate(list, evaluation, part, ruler.drawn_to)};
    std::array<ON_3dPoint, 2> ends{};
    std::array<ON_3dVector, 2> tangents{};
    std::array<double, 2> parameters{};
    sample(list, evaluation, part, rail, values, ends, tangents);
    if (curve && curve->GetClosestPoint(ends[0], &parameters[0]) && curve->GetClosestPoint(ends[1], &parameters[1]) && std::abs(parameters[1] - parameters[0]) > ON_ZERO_TOLERANCE) {
        curve->Trim(ON_Interval{std::min(parameters[0], parameters[1]), std::max(parameters[0], parameters[1])});
    }
    return Built{.strokes = stroke_of(std::move(curve), open_ends), .runs = {}, .fill = std::nullopt, .body = nullptr, .material = std::nullopt, .filled = {}, .wires = {}, .digest = 0U};
}

auto build_label(const List& list, Evaluation& evaluation, std::uint32_t part, const RasmRhinoPrimitive& row) -> Built {
    const RasmRhinoStyle& style = style_of(list, evaluation, list.rows.parts[part].style);
    const double height = evaluate(list, evaluation, part, std::span{style.states}[evaluation.placements[part].state].font_size) * evaluation.dpi;
    std::vector<Run> runs;
    runs.push_back(measure(reading_of(list, evaluation, part, row.data.label.readings, document_of(evaluation)),
                           list.rows.fonts[style.font].get(),
                           height,
                           static_cast<float>(static_cast<double>(style.tracking) * evaluation.dpi)));
    return Built{.strokes = {}, .runs = std::move(runs), .fill = std::nullopt, .body = nullptr, .material = std::nullopt, .filled = {}, .wires = {}, .digest = 0U};
}

auto built_of(const List& list, Evaluation& evaluation, std::uint32_t part, std::uint32_t primitive) -> Built {
    const RasmRhinoPrimitive& row = list.rows.primitives[primitive];
    switch (row.kind) {
    case RasmRhinoPrimitiveKindGeometry:
        return dispatch(*list.rows.geometries[row.data.geometry.geometry], Built{}, BuildVisit{.list = list, .evaluation = evaluation, .part = part, .row = row});
    case RasmRhinoPrimitiveKindSector:
        return build_sector(list, evaluation, part, row);
    case RasmRhinoPrimitiveKindPath:
        return build_path(list, evaluation, part, row);
    case RasmRhinoPrimitiveKindRuler:
        return build_ruler(list, evaluation, part, row);
    case RasmRhinoPrimitiveKindShape:
        return Built{.strokes = record_shape(row.data.shape), .runs = {}, .fill = std::nullopt, .body = nullptr, .material = std::nullopt, .filled = {}, .wires = {}, .digest = 0U};
    case RasmRhinoPrimitiveKindLabel:
        return build_label(list, evaluation, part, row);
    case RasmRhinoPrimitiveKindPoint:
    case RasmRhinoPrimitiveKindImage:
    case RasmRhinoPrimitiveKindObject:
        return Built{};
    }
    __builtin_verbose_trap("rasm-rhino", "an enumeration value past its cases reached a display list switch");
}

// --- [HEADS]

auto base_of(ON_Arrowhead::arrow_type type) -> double {
    const double* points = nullptr;
    const ON__UINT32 count = ON_Arrowhead::GetPoints(type, points);
    const ON_Line axis{ON_3dPoint::Origin, ON_3dPoint{-1.0, 0.0, 0.0}};
    return elements_of(points, 2UZ * count)
        .transform([&axis](std::span<const double> outline) {
            const std::size_t corners = outline.size() / 2U;
            const auto corner = [outline](std::size_t at) { return ON_3dPoint{outline[2U * at], outline[(2U * at) + 1U], 0.0}; };
            return -std::ranges::fold_left(std::views::iota(0UZ, corners), 0.0, [&](double nearest, std::size_t at) {
                const ON_Line edge{corner(at), corner((at + 1U) % corners)};
                double along = 0.0;
                double across = 0.0;
                return ON_Intersect(edge, axis, &along, &across) && along >= -ON_ZERO_TOLERANCE && along <= 1.0 + ON_ZERO_TOLERANCE ? std::min(nearest, edge.PointAt(along).x) : nearest;
            });
        })
        .value_or(0.0);
}

auto head_at(const CRhinoDisplayPipeline& pipeline, const ON_Curve& curve, ON_Arrowhead::arrow_type type, std::size_t end, double extent) -> std::optional<Head> {
    const double parameter = curve.Domain()[static_cast<int>(end)];
    const ON_Xform& placed = pipeline.ModelTransform();
    const ON_3dPoint point = placed * curve.PointAt(parameter);
    ON_3dVector along = placed * (end == 0U ? -curve.TangentAt(parameter) : curve.TangentAt(parameter));
    const double stretch = along.Length();
    double pixels = 0.0;
    if (type == ON_Arrowhead::arrow_type::None || type == ON_Arrowhead::arrow_type::UserBlock || !along.Unitize() || !pipeline.VP().GetWorldToScreenScale(point, &pixels) || pixels <= 0.0) {
        return std::nullopt;
    }
    const double size = extent * static_cast<double>(pipeline.DpiScale()) / pixels;
    ON_3dVector across = ON_CrossProduct(pipeline.VP().CameraZ(), along);
    if (!across.Unitize()) {
        across.PerpendicularTo(along);
        across.Unitize();
    }
    return Head{.xform = placed.Inverse() * ON_Xform{point, size * along, size * across, size * ON_CrossProduct(along, across)}, .trim = base_of(type) * size / stretch};
}

auto shaft_of(const ON_Curve& curve, const std::array<std::optional<Head>, 2>& heads) -> std::optional<ON_Interval> {
    const double start = heads[0] ? heads[0]->trim : 0.0;
    const double end = heads[1] ? heads[1]->trim : 0.0;
    double length = 0.0;
    if (!curve.GetLength(&length) || length <= start + end) {
        return std::nullopt;
    }
    const std::array<double, 2> fractions{start / length, 1.0 - (end / length)};
    std::array<double, 2> parameters{};
    return curve.GetNormalizedArcLengthPoints(static_cast<int>(fractions.size()), fractions.data(), parameters.data()) ? std::optional{ON_Interval{parameters[0], parameters[1]}} : std::nullopt;
}

// --- [DRAWING]

auto draw_lines(CRhinoDisplayPipeline& pipeline, std::span<const ON_Line> lines, ON_Color color, float width) -> void {
    if (CRhinoDisplayEngine* const engine = pipeline.Engine(); engine != nullptr && !lines.empty() && visible(color)) {
        engine->DrawLinesNoClip(static_cast<int>(lines.size()), lines.data(), color, width);
    }
}

auto draw_built(List& list, Evaluation& evaluation, std::uint32_t primitive, const Look& look, CRhinoDisplayPipeline& pipeline) -> void {
    Built& built = list.built[primitive];
    const float dpi = pipeline.DpiScale();
    const float width = static_cast<float>(look.width) * dpi;
    const float spread = 2.0F * static_cast<float>(look.halo_width) * dpi;
    const ON_Color fill = faded(look.fill, look.opacity);
    const ON_Color halo = faded(look.halo, look.opacity);
    const bool dashed = look.dash_on > 0.0F;
    if (built.fill && visible(fill)) {
        switch (const ON_Hatch& hatch = *built.fill; hatch.GetGradientType()) {
        case ON_GradientType::Linear:
        case ON_GradientType::Radial: {
            ON_SimpleArray<ON_ColorStop> stops;
            ON_3dPoint from;
            ON_3dPoint to;
            hatch.GetGradientColors(stops);
            hatch.GetGradientEndPoints(from, to);
            for (const int stop : std::views::iota(0, stops.Count())) {
                stops[stop].m_color = faded(stops[stop].m_color, look.opacity);
            }
            pipeline.DrawHatch(hatch, 0.0F, stops.Count(), stops.Array(), from, to, hatch.GetGradientType(), static_cast<float>(hatch.GetGradientRepeat()), ON_Color::UnsetColor, &built.filled);
            break;
        }
        case ON_GradientType::None:
        case ON_GradientType::LinearDisabled:
        case ON_GradientType::RadialDisabled:
            pipeline.DrawHatch(hatch, 0.0F, fill, ON_Color::UnsetColor, &built.filled);
            break;
        }
    }
    if (dashed || list.rows.primitives[primitive].kind == RasmRhinoPrimitiveKindRuler) {
        const Marks& marks = marks_of(list, evaluation, primitive, look, pipeline);
        for (const std::span<const ON_Line> lines : std::array<std::span<const ON_Line>, 2>{marks.lines, dashed ? std::span<const ON_Line>{marks.dashes} : std::span<const ON_Line>{}}) {
            if (spread > 0.0F) {
                draw_lines(pipeline, lines, halo, width + spread);
            }
            draw_lines(pipeline, lines, faded(look.stroke, look.opacity), width);
        }
    }
    for (Stroke& stroke : built.strokes) {
        const ON_Color color = faded(stroke.color.IsUnset() ? look.stroke : look.ink, look.opacity);
        const std::array<std::optional<Head>, 2> heads{head_at(pipeline, *stroke.curve, stroke.heads[0], 0U, look.extent), head_at(pipeline, *stroke.curve, stroke.heads[1], 1U, look.extent)};
        const bool headed = heads[0] || heads[1];
        const std::optional<ON_Interval> shaft = headed && !dashed ? shaft_of(*stroke.curve, heads) : std::nullopt;
        const auto line = [&](ON_Color paint, float thickness) {
            if (!headed) {
                pipeline.DrawCurve(*stroke.curve, paint, thickness, &stroke.cache);
            } else if (shaft) {
                pipeline.DrawCurve(ON_CurveProxy{stroke.curve.get(), *shaft}, paint, thickness, nullptr);
            }
        };
        if (!dashed && spread > 0.0F && visible(halo)) {
            line(halo, width + spread);
        }
        if (!dashed && visible(color)) {
            line(color, width);
        }
        for (const auto [head, type] : std::views::zip(heads, stroke.heads)) {
            if (head && visible(color)) {
                ON_Arrowhead arrowhead;
                arrowhead.SetArrowheadType(type);
                pipeline.DrawAnnotationArrowhead(arrowhead, head->xform, color, nullptr);
            }
        }
    }
}

auto screen_box(const CRhinoDisplayPipeline& pipeline, const ON_3dPoint& center, RasmRhinoSize2f size) -> std::expected<ON_4fRect, Refusal> {
    const double half_width = 0.5 * static_cast<double>(size.width * pipeline.DpiScale());
    const double half_height = 0.5 * static_cast<double>(size.height * pipeline.DpiScale());
    return present(pipeline.Engine(), Refusal::Declined).transform([&](const CRhinoDisplayEngine& engine) {
        const ON_2dPoint at = engine.WorldToScreenPoint(center);
        return ON_4fRect{static_cast<float>(at.x - half_width), static_cast<float>(at.y - half_height), static_cast<float>(at.x + half_width), static_cast<float>(at.y + half_height)};
    });
}

// --- [SNAPPING]

auto snap_point(const CRhinoObject& object, const CRhinoSnapContext& context, const ON_3dPoint& point, CRhinoSnapEvent& event) -> bool {
    if ((context.m_snap_mode & CRhinoAppSettings::os_point) == 0U || !context.SnapToPoint(point)) {
        return false;
    }
    CRhinoSnapEvent found;
    found.m_objref = CRhinoObjRef{&object};
    found.m_snap_mode = CRhinoAppSettings::os_point;
    found.m_near_point = point;
    found.m_snap___point = point;
    context.GetSnapDepth(point, &found.m_snap_depth, &found.m_snap_distance);
    found.m_near_depth = found.m_snap_depth;
    found.m_near_distance = found.m_snap_distance;
    return event.CompareAndUpdate(found);
}

auto snap_curve(const CRhinoObject& object, const CRhinoSnapContext& context, const ON_Curve& curve, const ON_Xform& placed, CRhinoSnapEvent& event) -> bool {
    ON_NurbsCurve nurbs;
    return curve.GetNurbForm(nurbs) != 0 && nurbs.Transform(placed) && RhinoSnapToNurbsCurve(&object, nurbs, context, event);
}

}

// --- [PRIMITIVES]

auto curve_of(const List& list, Evaluation& evaluation, std::uint32_t part, RasmRhinoRange places, int degree, RasmRhinoPathFlags flags) -> std::unique_ptr<ON_Curve> {
    return curve_through(places_of(list, evaluation, part, places), degree, flags);
}

auto build(const List& list, Evaluation& evaluation, std::uint32_t primitive, Built& built) -> void {
    const std::uint32_t part = part_of(list.rows, primitive);
    const std::uint64_t digest = digest_of(list, evaluation, part, primitive);
    if (built.digest != digest) {
        built = built_of(list, evaluation, part, primitive);
        built.digest = digest;
    }
}

auto draw(List& list, State& state, Evaluation& evaluation, std::uint32_t primitive, const Look& look, CRhinoDisplayPipeline& pipeline) -> std::expected<void, Refusal> {
    const std::uint32_t part = part_of(list.rows, primitive);
    const RasmRhinoPrimitive& row = list.rows.primitives[primitive];
    Built& built = list.built[primitive];
    switch (row.kind) {
    case RasmRhinoPrimitiveKindGeometry:
        draw_built(list, evaluation, primitive, look, pipeline);
        dispatch(*list.rows.geometries[row.data.geometry.geometry],
                 false,
                 DrawVisit{.pipeline = pipeline,
                           .built = built,
                           .look = look,
                           .fill = faded(look.fill, look.opacity),
                           .stroke = faded(look.stroke, look.opacity),
                           .ink = faded(look.ink, look.opacity),
                           .similar = pipeline.ModelTransform().IsSimilarity() != 0});
        return {};
    case RasmRhinoPrimitiveKindPoint: {
        const std::array<ON_3dPoint, 1> point{place_of(list, evaluation, part, row.data.point)};
        draw(pipeline, point, look);
        return {};
    }
    case RasmRhinoPrimitiveKindSector:
    case RasmRhinoPrimitiveKindPath:
    case RasmRhinoPrimitiveKindRuler:
    case RasmRhinoPrimitiveKindShape:
        draw_built(list, evaluation, primitive, look, pipeline);
        return {};
    case RasmRhinoPrimitiveKindLabel:
        return std::ranges::fold_left(
            evaluation.candidates | std::views::filter([primitive](const Candidate& held) { return held.claim == Claim::Label && held.primitive == primitive && held.accepted; }),
            std::expected<void, Refusal>{},
            [&](std::expected<void, Refusal> held, const Candidate& candidate) {
                const ON_4fRect box{static_cast<float>(candidate.min.x), static_cast<float>(candidate.min.y), static_cast<float>(candidate.max.x), static_cast<float>(candidate.max.y)};
                fill(pipeline, box, look);
                if (list.interaction.focused == part) {
                    outline(pipeline, box, look);
                }
                const std::expected<void, Refusal> written = write(pipeline, built.runs[candidate.run], candidate.at, candidate.angle, look);
                return held ? written : held;
            });
    case RasmRhinoPrimitiveKindImage:
        return screen_box(pipeline, place_of(list, evaluation, part, row.data.image.at), row.data.image.size).and_then([&](const ON_4fRect& box) {
            return blit(list, state, primitive, pipeline, box);
        });
    case RasmRhinoPrimitiveKindObject: {
        const CRhinoDoc* const source = pipeline.GeometrySource();
        if (const std::optional<const CRhinoObject&> object = object_of(source == nullptr ? std::nullopt : std::optional<const CRhinoDoc&>{*source}, row.data.object)) {
            const ON_Xform placed = pipeline.ModelTransform();
            const ON_Color stroke = faded(look.stroke, look.opacity);
            pipeline.DrawObject(&*object, &placed, visible(stroke) ? stroke : ON_Color::UnsetColor);
        }
        return {};
    }
    }
    __builtin_verbose_trap("rasm-rhino", "an enumeration value past its cases reached a display list switch");
}

auto draw(CRhinoDisplayPipeline& pipeline, std::span<const ON_3dPoint> points, const Look& look) -> void {
    const std::expected<ERhinoPointStyle, Refusal> style = point_styles.decode(look.row.get().point_style);
    const float dpi = pipeline.DpiScale();
    const float diameter = static_cast<float>(look.extent) * dpi;
    const float width = static_cast<float>(look.width) * dpi;
    const float inner = static_cast<float>(look.inner) * dpi;
    const float spread = 2.0F * static_cast<float>(look.halo_width) * dpi;
    const ON_Color halo = faded(look.halo, look.opacity);
    const ON_Color stroke = faded(look.stroke, look.opacity);
    const ON_Color fill = faded(look.fill, look.opacity);
    const int count = static_cast<int>(points.size());
    if (!style || points.empty()) {
        return;
    }
    if (spread > 0.0F && visible(halo)) {
        pipeline.DrawPoints(count, points.data(), *style, halo, halo, diameter + spread, width + spread, std::max(inner - spread, 0.0F), 0.0F, true, false);
    }
    if (visible(stroke) || visible(fill)) {
        pipeline.DrawPoints(count, points.data(), *style, stroke, fill, diameter, width, inner, 0.0F, true, false);
    }
}

auto bounds_of(const List& list, Evaluation& evaluation, std::uint32_t primitive) -> ON_BoundingBox {
    const std::uint32_t part = part_of(list.rows, primitive);
    const RasmRhinoPrimitive& row = list.rows.primitives[primitive];
    const Built& built = list.built[primitive];
    const auto join = [](ON_BoundingBox held, const ON_BoundingBox& next) {
        held.Union(next);
        return held;
    };
    const ON_BoundingBox drawn = std::ranges::fold_left(
        built.strokes | std::views::transform([](const Stroke& stroke) { return stroke.curve->BoundingBox(); }), built.fill ? built.fill->BoundingBox() : ON_BoundingBox::EmptyBoundingBox, join);
    const auto at = [&](const ON_3dPoint& point) { return join(drawn, ON_BoundingBox{point, point}); };
    switch (row.kind) {
    case RasmRhinoPrimitiveKindGeometry:
        return join(drawn, list.rows.geometries[row.data.geometry.geometry]->BoundingBox());
    case RasmRhinoPrimitiveKindPoint:
        return at(place_of(list, evaluation, part, row.data.point));
    case RasmRhinoPrimitiveKindLabel:
        return at(place_of(list, evaluation, part, row.data.label.at));
    case RasmRhinoPrimitiveKindImage:
        return at(place_of(list, evaluation, part, row.data.image.at));
    case RasmRhinoPrimitiveKindObject:
        return object_of(document_of(evaluation), row.data.object).transform([&](const CRhinoObject& object) { return join(drawn, object.BoundingBox()); }).value_or(drawn);
    case RasmRhinoPrimitiveKindSector:
    case RasmRhinoPrimitiveKindPath:
    case RasmRhinoPrimitiveKindRuler:
    case RasmRhinoPrimitiveKindShape:
        return drawn;
    }
    __builtin_verbose_trap("rasm-rhino", "an enumeration value past its cases reached a display list switch");
}

auto distance_of(const List& list, Evaluation& evaluation, std::uint32_t primitive, const CRhinoViewport& viewport, ON_2dPoint pointer) -> std::optional<double> {
    const std::uint32_t part = part_of(list.rows, primitive);
    const RasmRhinoPrimitive& row = list.rows.primitives[primitive];
    const Built& built = list.built[primitive];
    const Placement& placement = evaluation.placements[part];
    const double reach = static_cast<double>(style_of(list, evaluation, list.rows.parts[part].style).reach);
    const std::optional<CRhinoPickContext> context = pick_context_of(viewport, pointer, reach * evaluation.dpi, placement);
    const auto picked = [&](auto pick) { return context.and_then(pick).transform([reach](double normalized) { return normalized * reach; }); };
    const auto traced = [&built](const CRhinoPickContext& held) {
        return std::ranges::fold_left(built.strokes, inside_fill(held, built) ? std::optional{0.0} : std::nullopt, [&held](std::optional<double> nearest, const Stroke& stroke) {
            return nearer(nearest, curve_hit(held, *stroke.curve));
        });
    };
    const auto reached = [&](ON_2dPoint min, ON_2dPoint max) {
        const double distance = ON_BoundingBox{ON_3dPoint{min.x, min.y, 0.0}, ON_3dPoint{max.x, max.y, 0.0}}.MinimumDistanceTo(ON_3dPoint{pointer.x, pointer.y, 0.0}) / evaluation.dpi;
        return distance <= reach ? std::optional{distance} : std::nullopt;
    };
    switch (row.kind) {
    case RasmRhinoPrimitiveKindGeometry:
        return picked([&](const CRhinoPickContext& held) {
            return nearer(traced(held), dispatch(*list.rows.geometries[row.data.geometry.geometry], std::optional<double>{}, PickVisit{.context = held, .built = built}));
        });
    case RasmRhinoPrimitiveKindPoint:
        return picked([&](const CRhinoPickContext& held) { return point_hit(held, place_of(list, evaluation, part, row.data.point)); });
    case RasmRhinoPrimitiveKindSector:
    case RasmRhinoPrimitiveKindPath:
    case RasmRhinoPrimitiveKindRuler:
    case RasmRhinoPrimitiveKindShape:
        return picked(traced);
    case RasmRhinoPrimitiveKindLabel:
        return std::ranges::fold_left(evaluation.candidates
                                          | std::views::filter([primitive](const Candidate& held) { return held.claim == Claim::Label && held.primitive == primitive && held.accepted; }),
                                      std::optional<double>{},
                                      [&](std::optional<double> nearest, const Candidate& candidate) { return nearer(nearest, reached(candidate.min, candidate.max)); });
    case RasmRhinoPrimitiveKindImage: {
        ON_Xform screen;
        const ON_3dPoint at = viewport.VP().GetXform(ON::world_cs, ON::screen_cs, screen) ? screen * (placement.sized * place_of(list, evaluation, part, row.data.image.at)) : ON_3dPoint::UnsetPoint;
        const double half_width = 0.5 * static_cast<double>(row.data.image.size.width) * evaluation.dpi;
        const double half_height = 0.5 * static_cast<double>(row.data.image.size.height) * evaluation.dpi;
        return at.IsValid() ? reached(ON_2dPoint{at.x - half_width, at.y - half_height}, ON_2dPoint{at.x + half_width, at.y + half_height}) : std::nullopt;
    }
    case RasmRhinoPrimitiveKindObject:
        return picked([&](const CRhinoPickContext& held) {
            CRhinoObjRefArray hits;
            return object_of(document_of(evaluation), row.data.object).and_then([&](const CRhinoObject& object) { return object.Pick(held, hits) > 0 ? std::optional{0.0} : std::nullopt; });
        });
    }
    __builtin_verbose_trap("rasm-rhino", "an enumeration value past its cases reached a display list switch");
}

auto snap(const List& list, Evaluation& evaluation, std::uint32_t primitive, const CRhinoObject& object, const CRhinoSnapContext& context, CRhinoSnapEvent& event) -> bool {
    const std::uint32_t part = part_of(list.rows, primitive);
    const RasmRhinoPrimitive& row = list.rows.primitives[primitive];
    const Built& built = list.built[primitive];
    const ON_Xform& placed = evaluation.placements[part].sized;
    const auto traced = [&] {
        return std::ranges::fold_left(built.strokes, false, [&](bool snapped, const Stroke& stroke) { return snap_curve(object, context, *stroke.curve, placed, event) || snapped; });
    };
    switch (row.kind) {
    case RasmRhinoPrimitiveKindShape:
        return RhCheckObjectSnapPoints(
            shape_of(row.data.shape.kind).snaps[normal_of(row.data.shape) == CRhinoWidgetGeometry::dn_none ? 0U : 1U], context, event, placed * std::bit_cast<ON_Xform>(row.data.shape.unit));
    case RasmRhinoPrimitiveKindPoint:
        return snap_point(object, context, placed * place_of(list, evaluation, part, row.data.point), event);
    case RasmRhinoPrimitiveKindGeometry: {
        const ON_Brep* const brep = ON_Brep::Cast(built.body ? built.body.get() : list.rows.geometries[row.data.geometry.geometry].get());
        const bool edged = brep != nullptr && std::ranges::fold_left(std::views::iota(0, brep->m_E.Count()), false, [&](bool snapped, int edge) {
                               return snap_curve(object, context, brep->m_E[edge], placed, event) || snapped;
                           });
        return traced() || edged;
    }
    case RasmRhinoPrimitiveKindSector:
    case RasmRhinoPrimitiveKindPath:
    case RasmRhinoPrimitiveKindRuler:
        return traced();
    case RasmRhinoPrimitiveKindLabel:
    case RasmRhinoPrimitiveKindImage:
    case RasmRhinoPrimitiveKindObject:
        return false;
    }
    __builtin_verbose_trap("rasm-rhino", "an enumeration value past its cases reached a display list switch");
}

}
