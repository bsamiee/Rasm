#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <mdspan>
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

using Record = auto (*)(const CRhinoWidgetGeometry& source, IRhWidgetDrawCache& cache, bool capped, CRhinoWidgetGeometry::eDrawNormal normal, std::optional<const CRhinoWidgetGeometry::CSweep&> sweep)
    -> void;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::array<ON_Arrowhead::arrow_type, 2> open_ends{ON_Arrowhead::arrow_type::None, ON_Arrowhead::arrow_type::None};

constexpr std::array<std::array<CRhinoWidgetGeometry::eDrawNormal, 2>, 2> normals{
    {
        {CRhinoWidgetGeometry::dn_none, CRhinoWidgetGeometry::dn_backward},
        {CRhinoWidgetGeometry::dn_forward, CRhinoWidgetGeometry::dn_both},
    },
};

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

struct Pen {
    ON_Color halo;
    float width;
    float spread;
    bool dashed;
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

private:
    CRhWidgetDrawAttr attribute_ = [] {
        CRhWidgetDrawAttr seeded;
        seeded.m_col = ON_Color::UnsetColor;
        return seeded;
    }();

public:
    // --- [CURVES]

    auto AddArc(const ON_Arc& arc, const UUID&) -> void override { add(std::make_unique<ON_ArcCurve>(arc), ON_Arrowhead::arrow_type::None); }

    auto AddCircle(const ON_Circle& circle, const UUID&) -> void override { add(std::make_unique<ON_ArcCurve>(circle), ON_Arrowhead::arrow_type::None); }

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

    auto take() && -> std::vector<Stroke> { return std::move(strokes_); }

private:
    auto add(std::unique_ptr<ON_Curve> curve, ON_Arrowhead::arrow_type head) -> void {
        strokes_.push_back(Stroke{.curve = std::move(curve), .cache = {}, .color = attribute_.m_col, .heads = {ON_Arrowhead::arrow_type::None, head}});
    }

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

auto samples_of(const List& list, Evaluation& evaluation, std::uint32_t part, const RasmRhinoPath& path, Source source) -> ON_3dPointArray {
    const std::span<const RasmRhinoScalar> samples = slice(list.rows.scalars, path.samples);
    const std::span<const RasmRhinoScalar> spans = slice(list.rows.scalars, path.spans);
    const auto value = [&](const RasmRhinoScalar& scalar) noexcept { return scalar_of(list, evaluation, part, scalar, source); };
    const ON_Interval abscissa{value(spans[0]), value(spans[1])};
    const ON_Interval ordinate{value(spans[2]), value(spans[3])};
    const auto last = static_cast<double>(samples.size() - 1U);
    ON_3dPointArray points;
    assign_range(
        points, std::views::iota(0UZ, samples.size()), [&](std::size_t at) { return ON_3dPoint{abscissa.ParameterAt(static_cast<double>(at) / last), ordinate.ParameterAt(value(samples[at])), 0.0}; });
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

auto digest_of(const List& list, Evaluation& evaluation, std::uint32_t part, std::uint32_t primitive, Source source) -> std::uint64_t {
    const Rows& rows = list.rows;
    const RasmRhinoPrimitive& row = rows.primitives[primitive];
    const auto read = [&](ON__UINT32 crc, const RasmRhinoScalar& scalar) noexcept { return crc_of(crc, scalar_of(list, evaluation, part, scalar, source)); };
    const auto run = [&](ON__UINT32 crc, RasmRhinoRange range) noexcept { return std::ranges::fold_left(slice(rows.scalars, range), crc, read); };
    const auto place = [&](ON__UINT32 crc, const RasmRhinoPlace& at) noexcept { return read(read(read(crc, at.x), at.y), at.z); };
    const ON__UINT32 kind = crc_of(0U, static_cast<double>(row.kind));
    const ON__UINT32 filled = row.fill.count == 0U ? kind : [&](const RasmRhinoGradient& gradient) {
        return std::ranges::fold_left(slice(rows.stops, gradient.stops), read(place(place(kind, gradient.from), gradient.to), gradient.repeat), [&](ON__UINT32 held, const RasmRhinoStop& stop) {
            return run(read(held, stop.position), stop.color_components);
        });
    }(rows.gradients[row.fill.first]);
    const auto digest = [&list](ON__UINT32 crc) noexcept { return (std::uint64_t{list.defined} << 32U) | crc; };
    switch (row.kind) {
    case RasmRhinoPrimitiveKindGeometry:
    case RasmRhinoPrimitiveKindPoint:
    case RasmRhinoPrimitiveKindShape:
    case RasmRhinoPrimitiveKindImage:
    case RasmRhinoPrimitiveKindObject:
        return digest(filled);
    case RasmRhinoPrimitiveKindSector:
        return digest(place(read(read(read(read(filled, row.data.sector.inner), row.data.sector.outer), row.data.sector.from), row.data.sector.to), row.data.sector.origin));
    case RasmRhinoPrimitiveKindPath:
        return digest(run(run(run(filled, row.data.path.places), row.data.path.samples), row.data.path.spans));
    case RasmRhinoPrimitiveKindRuler: {
        const RasmRhinoRail& rail = rows.rails[row.data.ruler.rail];
        return digest(run(read(read(read(read(filled, row.data.ruler.drawn_from), row.data.ruler.drawn_to), rail.from), rail.to), rail.places));
    }
    case RasmRhinoPrimitiveKindLabel: {
        const RasmRhinoStyleState state = evaluation.placements[part].state;
        const std::span<const RasmRhinoReadoutRun> runs = slice(rows.readout_runs, row.data.label.readout);
        const ON__UINT32 read_runs =
            std::ranges::fold_left(runs,
                                   read(crc_of(crc_of(filled, static_cast<double>(state)), evaluation.dpi), std::span{style_of(list, evaluation, rows.parts[part].style).states}[state].font_size),
                                   [&](ON__UINT32 held, const RasmRhinoReadoutRun& readout_run) { return read(held, readout_run.value); });
        const std::span<const std::uint32_t> moved =
            std::ranges::contains(runs, RasmRhinoReadoutKindDisplacement, &RasmRhinoReadoutRun::kind)
                ? list.interaction.pressed.transform([&rows](const Press& press) { return std::span<const std::uint32_t>{rows.writes[press.part]}; }).value_or(std::span<const std::uint32_t>{})
                : std::span<const std::uint32_t>{};
        return digest(std::ranges::fold_left(
            moved, read_runs, [&list](ON__UINT32 held, std::uint32_t component) { return crc_of(crc_of(held, list.values[component].current), list.values[component].initial); }));
    }
    }
    unreachable_enumerator();
}

// --- [CURVES]

auto curve_through(ON_3dPointArray points, int degree, RasmRhinoPathFlags flags) -> std::unique_ptr<ON_Curve> {
    const bool closed = has_flag(flags, RasmRhinoPathFlagBitsClosed);
    const int count = points.Count();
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

auto stroke_of(std::unique_ptr<ON_Curve> curve, std::array<ON_Arrowhead::arrow_type, 2> heads) -> std::vector<Stroke> {
    std::vector<Stroke> strokes;
    if (curve) {
        const bool open = !curve->IsClosed();
        strokes.push_back(Stroke{.curve = std::move(curve), .cache = {}, .color = ON_Color::UnsetColor, .heads = open ? heads : open_ends});
    }
    return strokes;
}

auto heads_of(RasmRhinoArrowType start, RasmRhinoArrowType end) -> std::array<ON_Arrowhead::arrow_type, 2> {
    return {ON_Arrowhead::ArrowTypeFromUnsigned(static_cast<unsigned int>(start)), ON_Arrowhead::ArrowTypeFromUnsigned(static_cast<unsigned int>(end))};
}

// --- [FILLS]

auto fill_of(const ON_Plane& plane, std::span<const Stroke> loops) -> std::optional<ON_Hatch> {
    ON_SimpleArray<const ON_Curve*> curves{loops.size()};
    for (const Stroke& stroke : loops) {
        curves.Append(stroke.curve.get());
    }
    ON_Hatch hatch;
    hatch.SetPlane(plane);
    return hatch.ReplaceLoops(curves) ? std::optional{hatch} : std::nullopt;
}

auto boundary_fill_of(std::span<const Stroke> strokes) -> std::optional<ON_Hatch> {
    ON_Plane plane;
    return !strokes.empty() && strokes.front().curve->IsClosed() && strokes.front().curve->IsPlanar(&plane) ? fill_of(plane, strokes) : std::nullopt;
}

auto grade(const List& list, Evaluation& evaluation, std::uint32_t part, RasmRhinoRange fill, ON_Hatch hatch) -> ON_Hatch {
    if (fill.count == 0U) {
        return hatch;
    }
    const RasmRhinoGradient& gradient = list.rows.gradients[fill.first];
    const ON_SimpleArray<ON_ColorStop> stops = simple_array_of(slice(list.rows.stops, gradient.stops), [&](const RasmRhinoStop& stop) {
        return ON_ColorStop{color_at(list, evaluation, part, stop.color_components, stop.color), evaluate(list, evaluation, part, stop.position)};
    });
    hatch.SetGradientType(static_cast<ON_GradientType>(gradient.type));
    hatch.SetGradientColors(stops);
    hatch.SetGradientEndPoints(place_of(list, evaluation, part, gradient.from, Source::Current), place_of(list, evaluation, part, gradient.to, Source::Current));
    hatch.SetGradientRepeat(evaluate(list, evaluation, part, gradient.repeat));
    return hatch;
}

// --- [SHAPES]

constexpr auto shape_of(RasmRhinoShapeKind kind) noexcept -> ShapeRow {
    switch (kind) {
    case RasmRhinoShapeKindBox:
        return {
            .snaps = {sng_box, sng_box},
            .record =
                [](const CRhinoWidgetGeometry& source, IRhWidgetDrawCache& cache, bool, CRhinoWidgetGeometry::eDrawNormal, std::optional<const CRhinoWidgetGeometry::CSweep&>) {
                    source.AddBoxToDrawCache(cache, ON_Xform::IdentityTransformation, ON_nil_uuid);
                },
        };
    case RasmRhinoShapeKindPlane:
        return {
            .snaps = {sng_plane_uv, sng_plane_uvw},
            .record =
                [](const CRhinoWidgetGeometry& source, IRhWidgetDrawCache& cache, bool capped, CRhinoWidgetGeometry::eDrawNormal normal, std::optional<const CRhinoWidgetGeometry::CSweep&>) {
                    source.AddPlaneToDrawCache(cache, ON_Xform::IdentityTransformation, ON_nil_uuid, capped, normal);
                },
        };
    case RasmRhinoShapeKindEllipsoid:
        return {
            .snaps = {sng_sphere, sng_sphere},
            .record =
                [](const CRhinoWidgetGeometry& source, IRhWidgetDrawCache& cache, bool, CRhinoWidgetGeometry::eDrawNormal, std::optional<const CRhinoWidgetGeometry::CSweep&> sweep) {
                    source.AddEllipsoidToDrawCache(cache, ON_Xform::IdentityTransformation, ON_nil_uuid, sweep ? &*sweep : nullptr);
                },
        };
    case RasmRhinoShapeKindCylinder:
        return {
            .snaps = {sng_cylinder, sng_cylinder},
            .record =
                [](const CRhinoWidgetGeometry& source, IRhWidgetDrawCache& cache, bool capped, CRhinoWidgetGeometry::eDrawNormal, std::optional<const CRhinoWidgetGeometry::CSweep&> sweep) {
                    source.AddCylinderToDrawCache(cache, ON_Xform::IdentityTransformation, ON_nil_uuid, capped, sweep ? &*sweep : nullptr);
                },
        };
    }
    unreachable_enumerator();
}

auto normal_of(const RasmRhinoShape& shape) noexcept -> CRhinoWidgetGeometry::eDrawNormal {
    return normals[has_flag(shape.flags, RasmRhinoShapeFlagBitsNormalForward) ? 1U : 0U][has_flag(shape.flags, RasmRhinoShapeFlagBitsNormalBackward) ? 1U : 0U];
}

auto sweep_of(const RasmRhinoSweep& sweep) -> std::optional<CRhinoWidgetGeometry::CSweep> {
    if (std::bit_cast<std::array<std::uint64_t, 6>>(sweep) == std::array<std::uint64_t, 6>{}) {
        return std::nullopt;
    }
    CRhinoWidgetGeometry::CSweep decoded;
    decoded.angles = {.dHorzSweepSta = sweep.horizontal.t0, .dHorzSweepEnd = sweep.horizontal.t1, .dVertSweepSta = sweep.vertical.t0, .dVertSweepEnd = sweep.vertical.t1};
    decoded.iNumLat = sweep.latitudes;
    decoded.iNumLon = sweep.longitudes;
    decoded.iHighlightLatMod = sweep.latitude_highlight;
    decoded.iHighlightLonMod = sweep.longitude_highlight;
    return decoded;
}

auto record_shape(const RasmRhinoShape& shape) -> std::vector<Stroke> {
    const ShapeSource source;
    Recorder recorder;
    const std::optional<CRhinoWidgetGeometry::CSweep> sweep = sweep_of(shape.sweep);
    shape_of(shape.kind)
        .record(source, recorder, has_flag(shape.flags, RasmRhinoShapeFlagBitsCapped), normal_of(shape), sweep ? std::optional<const CRhinoWidgetGeometry::CSweep&>{*sweep} : std::nullopt);
    const auto unit = std::bit_cast<ON_Xform>(shape.unit);
    std::vector<Stroke> strokes = std::move(recorder).take() | std::views::as_rvalue | std::views::transform([&unit, similar = unit.IsSimilarity() != 0](Stroke stroke) {
                                      std::unique_ptr<ON_Curve> curve = similar ? std::move(stroke.curve) : std::unique_ptr<ON_Curve>{stroke.curve->NurbsCurve()};
                                      stroke.curve = curve && curve->Transform(unit) ? std::move(curve) : nullptr;
                                      return stroke;
                                  })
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

auto inside_fill(const CRhinoPickContext& context, const PrimitiveCache& built) -> bool {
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
    }(geometry, std::move(otherwise), apply, std::type_identity<DrawableClasses>{});
}

struct BuildVisit {
    std::reference_wrapper<const List> list;
    std::reference_wrapper<Evaluation> evaluation;
    std::uint32_t part;
    std::reference_wrapper<const RasmRhinoPrimitive> row;

    auto operator()(const ON_Curve& curve) const -> PrimitiveCache {
        std::vector<Stroke> strokes = stroke_of(std::unique_ptr<ON_Curve>{curve.DuplicateCurve()}, open_ends);
        std::optional<ON_Hatch> fill = boundary_fill_of(strokes).transform([this](const ON_Hatch& hatch) { return grade(list, evaluation, part, row.get().fill, hatch); });
        return PrimitiveCache{
            .strokes = std::move(strokes),
            .runs = {},
            .fill = std::move(fill),
            .body = nullptr,
            .subd = {},
            .material = std::nullopt,
            .filled = {},
            .wires = {},
            .digest = 0U,
        };
    }

    auto operator()(const ON_Hatch& hatch) const -> PrimitiveCache {
        std::vector<Stroke> strokes =
            std::views::iota(0, hatch.LoopCount())
            | std::views::transform([&hatch](int loop) { return Stroke{.curve = std::unique_ptr<ON_Curve>{hatch.LoopCurve3d(loop)}, .cache = {}, .color = ON_Color::UnsetColor, .heads = open_ends}; })
            | std::ranges::to<std::vector>();
        std::erase_if(strokes, [](const Stroke& stroke) { return stroke.curve == nullptr; });
        return PrimitiveCache{
            .strokes = std::move(strokes),
            .runs = {},
            .fill = grade(list, evaluation, part, row.get().fill, hatch),
            .body = nullptr,
            .subd = {},
            .material = std::nullopt,
            .filled = {},
            .wires = {},
            .digest = 0U,
        };
    }

    auto operator()(const ON_Mesh&) const -> PrimitiveCache { return build_shaded(nullptr, {}); }

    auto operator()(const ON_Brep&) const -> PrimitiveCache { return build_shaded(nullptr, {}); }

    auto operator()(const ON_Surface& surface) const -> PrimitiveCache { return build_shaded(std::unique_ptr<ON_Geometry>{surface.BrepForm()}, {}); }

    auto operator()(const ON_SubD& subd) const -> PrimitiveCache { return build_shaded(nullptr, CRhinoSubDDisplay::Create(subd)); }

    auto operator()(const ON_Annotation& annotation) const -> PrimitiveCache {
        return PrimitiveCache{
            .strokes = {},
            .runs = {},
            .fill = std::nullopt,
            .body = std::unique_ptr<ON_Geometry>{annotation.Duplicate()},
            .subd = {},
            .material = std::nullopt,
            .filled = {},
            .wires = {},
            .digest = 0U,
        };
    }

    auto operator()(const ON_PointCloud&) const -> PrimitiveCache { return PrimitiveCache{}; }

    auto operator()(const ON_TextDot&) const -> PrimitiveCache { return PrimitiveCache{}; }

    auto operator()(const ON_Light&) const -> PrimitiveCache { return PrimitiveCache{}; }

    auto operator()(const ON_NurbsCage&) const -> PrimitiveCache { return PrimitiveCache{}; }

    auto build_shaded(std::unique_ptr<ON_Geometry> body, CRhinoSubDDisplay subd) const -> PrimitiveCache {
        const ON_wString& texture = text_of(list.get().rows, row.get().data.geometry.texture);
        ON_Material material;
        if (!texture.IsEmpty()) {
            material.SetDiffuse(ON_Color::White);
            material.SetDisableLighting(true);
            material.AddTexture(static_cast<const wchar_t*>(texture), ON_Texture::TYPE::bitmap_texture);
        }
        return PrimitiveCache{
            .strokes = {},
            .runs = {},
            .fill = std::nullopt,
            .body = std::move(body),
            .subd = std::move(subd),
            .material = CDisplayPipelineMaterial{material},
            .filled = {},
            .wires = {},
            .digest = 0U,
        };
    }
};

struct DrawVisit {
    std::reference_wrapper<CRhinoDisplayPipeline> pipeline;
    std::reference_wrapper<PrimitiveCache> built;
    std::reference_wrapper<const Look> look;
    ON_Color fill;
    ON_Color stroke;
    ON_Color ink;
    bool similar;

    auto operator()(const ON_Curve&) const -> bool { return true; }

    auto operator()(const ON_Hatch&) const -> bool { return true; }

    auto operator()(const ON_PointCloud& cloud) const -> bool {
        if (const std::expected<ERhinoPointStyle, Refusal> style = point_styles.decode(look.get().row.get().point_style); style && visible(stroke)) {
            pipeline.get().DrawPointCloud(cloud, static_cast<float>(look.get().extent * look.get().dpi), *style, stroke, &built.get().wires);
        }
        return true;
    }

    auto operator()(const ON_Mesh& mesh) const -> bool {
        if (shades()) {
            const std::array<const ON_Mesh*, 1> meshes{&mesh};
            const std::array<CRhinoCacheHandle*, 1> caches{&built.get().filled};
            pipeline.get().DrawShadedMeshes(meshes.data(), 1, &*built.get().material, caches.data());
        }
        if (visible(stroke)) {
            pipeline.get().DrawWireframeMesh(mesh, stroke, &built.get().wires);
        }
        return true;
    }

    auto operator()(const ON_Brep& brep) const -> bool {
        if (shades()) {
            pipeline.get().DrawShadedBrep(&brep, &*built.get().material, &built.get().filled);
        }
        if (visible(stroke)) {
            pipeline.get().DrawBrep(&brep, stroke, 1, false, &built.get().wires);
        }
        return true;
    }

    auto operator()(const ON_Surface&) const -> bool {
        const ON_Brep* const form = ON_Brep::Cast(built.get().body.get());
        return form == nullptr || (*this)(*form);
    }

    auto operator()(const ON_SubD&) const -> bool {
        CRhinoSubDDisplayAttributes attributes;
        attributes.m_bDrawEdges = visible(stroke);
        attributes.m_bDrawSurface = shades();
        attributes.SetMaterialOverride(&*built.get().material);
        pipeline.get().PushObjectColor(stroke);
        pipeline.get().DrawSubD(built.get().subd, attributes);
        pipeline.get().PopObjectColor();
        return true;
    }

    auto operator()(const ON_Annotation&) const -> bool {
        if (ON_Annotation* const copy = ON_Annotation::Cast(built.get().body.get()); copy != nullptr && visible(ink)) {
            pipeline.get().DrawAnnotation(*copy, ink, nullptr, &built.get().filled);
        }
        return true;
    }

    auto operator()(const ON_TextDot& dot) const -> bool {
        pipeline.get().DrawDot(dot, fill, ink, stroke, &built.get().filled);
        return true;
    }

    auto operator()(const ON_Light& light) const -> bool {
        pipeline.get().DrawLight(light, stroke);
        return true;
    }

    auto operator()(const ON_NurbsCage& cage) const -> bool {
        pipeline.get().PushObjectColor(stroke);
        pipeline.get().DrawNurbsCage(cage, 1);
        pipeline.get().PopObjectColor();
        return true;
    }

    auto shades() const -> bool {
        std::optional<CDisplayPipelineMaterial>& material = built.get().material;
        const bool textured = material && material->m_FrontMaterial.m_textures.Count() > 0;
        if (!material || !visible(fill) || (textured && !similar)) {
            return false;
        }
        material->m_FrontMaterial.SetDiffuse(textured ? ON_Color::White : ON_Color{fill.Red(), fill.Green(), fill.Blue()});
        material->m_FrontMaterial.SetTransparency(fill.FractionAlpha());
        return true;
    }
};

struct PickVisit {
    std::reference_wrapper<const CRhinoPickContext> context;
    std::reference_wrapper<const PrimitiveCache> built;

    auto operator()(const ON_Curve&) const -> std::optional<double> { return std::nullopt; }

    auto operator()(const ON_Hatch&) const -> std::optional<double> { return std::nullopt; }

    auto operator()(const ON_PointCloud& cloud) const -> std::optional<double> {
        int index = 0;
        double depth = 0.0;
        double distance = 0.0;
        return context.get().PickPointCloud(cloud.m_P.Count(), cloud.m_P.Array(), &index, &depth, &distance) ? std::optional{distance} : std::nullopt;
    }

    auto operator()(const ON_Mesh& mesh) const -> std::optional<double> {
        double depth = 0.0;
        double distance = 0.0;
        return context.get().PickMesh(&mesh, 1, nullptr, nullptr, nullptr, &depth, &distance, nullptr, nullptr) ? std::optional{distance} : std::nullopt;
    }

    auto operator()(const ON_Brep& brep) const -> std::optional<double> {
        return std::ranges::fold_left(
            std::views::iota(0, brep.m_E.Count()), std::optional<double>{}, [this, &brep](std::optional<double> nearest, int edge) { return nearer(nearest, curve_hit(context, brep.m_E[edge])); });
    }

    auto operator()(const ON_Surface&) const -> std::optional<double> {
        const ON_Brep* const form = ON_Brep::Cast(built.get().body.get());
        return form == nullptr ? std::nullopt : (*this)(*form);
    }

    auto operator()(const ON_SubD& subd) const -> std::optional<double> {
        ON_SimpleArray<ON_SubDComponentPoint> points;
        const unsigned int hits = context.get().PickSubD(ON_SubDMeshFragmentIterator{subd}, CRhinoSubDPickSettings::Defaults, points);
        return std::ranges::fold_left(std::views::iota(0U, hits), std::optional<double>{}, [&points](std::optional<double> nearest, unsigned int at) {
            return nearer(nearest, points[static_cast<int>(at)].m_pick_point.m_distance);
        });
    }

    auto operator()(const ON_Annotation& annotation) const -> std::optional<double> { return context.get().PickBox(annotation.BoundingBox()) ? std::optional{0.0} : std::nullopt; }

    auto operator()(const ON_TextDot& dot) const -> std::optional<double> { return point_hit(context, dot.CenterPoint()); }

    auto operator()(const ON_Light& light) const -> std::optional<double> {
        ON_3dPoint point;
        double depth = 0.0;
        double distance = 0.0;
        return context.get().PickLight(light, point, &depth, &distance) ? std::optional{distance} : std::nullopt;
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
            return to[axis] < counts[axis] && context.get().PickLine(ON_Line{vertex(from), vertex(to)}, &parameter, &depth, &distance) ? nearer(nearest, distance) : nearest;
        });
    }
};

// --- [BUILDS]

auto build_sector(const List& list, Evaluation& evaluation, std::uint32_t part, const RasmRhinoPrimitive& row, Source source) -> PrimitiveCache {
    const RasmRhinoSector& sector = row.data.sector;
    const double inner = scalar_of(list, evaluation, part, sector.inner, source);
    const double outer = scalar_of(list, evaluation, part, sector.outer, source);
    const double from = scalar_of(list, evaluation, part, sector.from, source);
    const double to = scalar_of(list, evaluation, part, sector.to, source);
    const ON_Plane plane = frame_at(list, evaluation, part, sector.plane, sector.origin, source);
    const double sweep = std::abs(to - from);
    const bool full = sweep >= ON_2PI || equal(sweep, ON_2PI);
    const ON_Interval angles{std::min(from, to), full ? std::min(from, to) + ON_2PI : std::max(from, to)};
    const auto arc_at = [&](double radius) { return std::make_unique<ON_ArcCurve>(ON_Arc{ON_Circle{plane, radius}, angles}); };
    if (outer <= 0.0) {
        return PrimitiveCache{};
    }
    if (equal(outer, inner)) {
        std::unique_ptr<ON_Curve> arc = arc_at(outer);
        if (from > to) {
            arc->Reverse();
        }
        return PrimitiveCache{
            .strokes = stroke_of(std::move(arc), heads_of(sector.start_arrow, sector.end_arrow)),
            .runs = {},
            .fill = std::nullopt,
            .body = nullptr,
            .subd = {},
            .material = std::nullopt,
            .filled = {},
            .wires = {},
            .digest = 0U,
        };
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
            boundary->Append(std::make_unique<ON_LineCurve>(rim_end, plane.origin).release());
            boundary->Append(std::make_unique<ON_LineCurve>(plane.origin, rim_start).release());
        }
        loops.push_back(Stroke{.curve = std::move(boundary), .cache = {}, .color = ON_Color::UnsetColor, .heads = open_ends});
    }
    std::optional<ON_Hatch> fill = fill_of(plane, loops).transform([&](const ON_Hatch& hatch) { return grade(list, evaluation, part, row.fill, hatch); });
    return PrimitiveCache{
        .strokes = std::move(loops),
        .runs = {},
        .fill = std::move(fill),
        .body = nullptr,
        .subd = {},
        .material = std::nullopt,
        .filled = {},
        .wires = {},
        .digest = 0U,
    };
}

auto build_path(const List& list, Evaluation& evaluation, std::uint32_t part, const RasmRhinoPrimitive& row, Source source) -> PrimitiveCache {
    const RasmRhinoPath& path = row.data.path;
    std::unique_ptr<ON_Curve> curve = path.places.count > 0U ? curve_of(list, evaluation, part, path.places, path.degree, path.flags, source)
                                                             : curve_through(samples_of(list, evaluation, part, path, source), path.degree, path.flags);
    std::vector<Stroke> strokes = stroke_of(std::move(curve), heads_of(path.start_arrow, path.end_arrow));
    std::optional<ON_Hatch> fill = boundary_fill_of(strokes).transform([&](const ON_Hatch& hatch) { return grade(list, evaluation, part, row.fill, hatch); });
    return PrimitiveCache{
        .strokes = std::move(strokes),
        .runs = {},
        .fill = std::move(fill),
        .body = nullptr,
        .subd = {},
        .material = std::nullopt,
        .filled = {},
        .wires = {},
        .digest = 0U,
    };
}

auto build_ruler(const List& list, Evaluation& evaluation, std::uint32_t part, const RasmRhinoPrimitive& row) -> PrimitiveCache {
    return PrimitiveCache{
        .strokes = stroke_of(ruler_curve_of(list, evaluation, part, row.data.ruler), open_ends),
        .runs = {},
        .fill = std::nullopt,
        .body = nullptr,
        .subd = {},
        .material = std::nullopt,
        .filled = {},
        .wires = {},
        .digest = 0U,
    };
}

auto build_label(const List& list, Evaluation& evaluation, std::uint32_t part, const RasmRhinoPrimitive& row) -> PrimitiveCache {
    const RasmRhinoStyle& style = style_of(list, evaluation, list.rows.parts[part].style);
    const double height = evaluate(list, evaluation, part, std::span{style.states}[evaluation.placements[part].state].font_size) * evaluation.dpi;
    std::vector<Run> runs;
    runs.push_back(measure(readout_text_of(list, evaluation, part, row.data.label.readout, document_of(evaluation)),
                           list.rows.fonts[style.font].get(),
                           height,
                           static_cast<double>(style.tracking) * evaluation.dpi,
                           style.flags));
    return PrimitiveCache{
        .strokes = {},
        .runs = std::move(runs),
        .fill = std::nullopt,
        .body = nullptr,
        .subd = {},
        .material = std::nullopt,
        .filled = {},
        .wires = {},
        .digest = 0U,
    };
}

auto cache_of(const List& list, Evaluation& evaluation, std::uint32_t part, std::uint32_t primitive, Source source) -> PrimitiveCache {
    const RasmRhinoPrimitive& row = list.rows.primitives[primitive];
    switch (row.kind) {
    case RasmRhinoPrimitiveKindGeometry:
        return dispatch(*list.rows.geometries[row.data.geometry.geometry], PrimitiveCache{}, BuildVisit{.list = list, .evaluation = evaluation, .part = part, .row = row});
    case RasmRhinoPrimitiveKindSector:
        return build_sector(list, evaluation, part, row, source);
    case RasmRhinoPrimitiveKindPath:
        return build_path(list, evaluation, part, row, source);
    case RasmRhinoPrimitiveKindRuler:
        return build_ruler(list, evaluation, part, row);
    case RasmRhinoPrimitiveKindShape:
        return PrimitiveCache{
            .strokes = record_shape(row.data.shape),
            .runs = {},
            .fill = std::nullopt,
            .body = nullptr,
            .subd = {},
            .material = std::nullopt,
            .filled = {},
            .wires = {},
            .digest = 0U,
        };
    case RasmRhinoPrimitiveKindLabel:
        return build_label(list, evaluation, part, row);
    case RasmRhinoPrimitiveKindPoint:
    case RasmRhinoPrimitiveKindImage:
    case RasmRhinoPrimitiveKindObject:
        return PrimitiveCache{};
    }
    unreachable_enumerator();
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

auto head_at(const CRhinoDisplayPipeline& pipeline, const ON_Curve& curve, ON_Arrowhead::arrow_type type, std::size_t end, double extent, double dpi) -> std::optional<Head> {
    const double parameter = curve.Domain()[static_cast<int>(end)];
    const ON_Xform& placed = pipeline.ModelTransform();
    const ON_3dPoint point = placed * curve.PointAt(parameter);
    ON_3dVector along = placed * (end == 0U ? -curve.TangentAt(parameter) : curve.TangentAt(parameter));
    const double stretch = along.Length();
    double pixels = 0.0;
    if (type == ON_Arrowhead::arrow_type::None || type == ON_Arrowhead::arrow_type::UserBlock || !along.Unitize() || !pipeline.VP().GetWorldToScreenScale(point, &pixels) || pixels <= 0.0) {
        return std::nullopt;
    }
    const double size = extent * dpi / pixels;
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

auto draw_lines(const CRhinoDisplayPipeline& pipeline, std::span<const ON_Line> lines, ON_Color color, float width) -> void {
    if (CRhinoDisplayEngine* const engine = pipeline.Engine(); engine != nullptr && !lines.empty() && visible(color)) {
        engine->DrawLinesNoClip(static_cast<int>(lines.size()), lines.data(), color, width);
    }
}

auto pen_of(const Look& look) -> Pen {
    const auto dpi = static_cast<float>(look.dpi);
    return Pen{
        .halo = with_opacity(look.halo, look.opacity),
        .width = static_cast<float>(look.width) * dpi,
        .spread = 2.0F * look.halo_width * dpi,
        .dashed = look.dash_on > 0.0F,
    };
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
        for (const int stop : std::views::iota(0, stops.Count())) {
            stops[stop].m_color = with_opacity(stops[stop].m_color, opacity);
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

auto draw_stroke(CRhinoDisplayPipeline& pipeline, Stroke& stroke, const Look& look, const Pen& pen) -> void {
    const ON_Color color = with_opacity(stroke.color.IsUnset() ? look.stroke : look.ink, look.opacity);
    const std::array<std::optional<Head>, 2> heads{
        head_at(pipeline, *stroke.curve, stroke.heads[0], 0U, look.extent, look.dpi),
        head_at(pipeline, *stroke.curve, stroke.heads[1], 1U, look.extent, look.dpi),
    };
    const bool headed = heads[0] || heads[1];
    const std::optional<ON_Interval> shaft = headed && !pen.dashed ? shaft_of(*stroke.curve, heads) : std::nullopt;
    const auto line = [&](ON_Color paint, float thickness) {
        if (!headed) {
            pipeline.DrawCurve(*stroke.curve, paint, thickness, &stroke.cache);
        } else if (shaft) {
            pipeline.DrawCurve(ON_CurveProxy{stroke.curve.get(), *shaft}, paint, thickness, nullptr);
        }
    };
    if (!pen.dashed && pen.spread > 0.0F && visible(pen.halo)) {
        line(pen.halo, pen.width + pen.spread);
    }
    if (!pen.dashed && visible(color)) {
        line(color, pen.width);
    }
    for (const auto [head, type] : std::views::zip(heads, stroke.heads)) {
        if (head && visible(color)) {
            ON_Arrowhead arrowhead;
            arrowhead.SetArrowheadType(type);
            pipeline.DrawAnnotationArrowhead(arrowhead, head->xform, color, nullptr);
        }
    }
}

auto draw_cache(const List& list, Evaluation& evaluation, std::uint32_t primitive, PrimitiveCache& built, const Look& look, CRhinoDisplayPipeline& pipeline) -> void {
    const Pen pen = pen_of(look);
    if (const ON_Color fill = with_opacity(look.fill, look.opacity); built.fill && visible(fill)) {
        draw_fill(pipeline, *built.fill, fill, look.opacity, built.filled);
    }
    if (pen.dashed || list.rows.primitives[primitive].kind == RasmRhinoPrimitiveKindRuler) {
        const Marks& marks = marks_of(list, evaluation, primitive, look, pipeline);
        for (const std::span<const ON_Line> lines : std::array<std::span<const ON_Line>, 2>{marks.lines, pen.dashed ? std::span<const ON_Line>{marks.dashes} : std::span<const ON_Line>{}}) {
            if (pen.spread > 0.0F) {
                draw_lines(pipeline, lines, pen.halo, pen.width + pen.spread);
            }
            draw_lines(pipeline, lines, with_opacity(look.stroke, look.opacity), pen.width);
        }
    }
    for (Stroke& stroke : built.strokes) {
        draw_stroke(pipeline, stroke, look, pen);
    }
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

auto places_of(const List& list, Evaluation& evaluation, std::uint32_t part, RasmRhinoRange places, Source source) -> ON_3dPointArray {
    const std::span<const RasmRhinoScalar> scalars = slice(list.rows.scalars, places);
    const std::mdspan<const RasmRhinoScalar, std::extents<std::size_t, std::dynamic_extent, 3>> coordinates{scalars.data(), scalars.size() / 3U};
    ON_3dPointArray points;
    assign_range(points, std::views::iota(0UZ, coordinates.extent(0)), [&](std::size_t at) {
        return place_of(list, evaluation, part, RasmRhinoPlace{.x = coordinates[at, 0], .y = coordinates[at, 1], .z = coordinates[at, 2]}, source);
    });
    return points;
}

auto curve_of(const List& list, Evaluation& evaluation, std::uint32_t part, RasmRhinoRange places, int degree, RasmRhinoPathFlags flags, Source source) -> std::unique_ptr<ON_Curve> {
    return curve_through(places_of(list, evaluation, part, places, source), degree, flags);
}

auto build(const List& list, Evaluation& evaluation, std::uint32_t primitive, Source source, PrimitiveCache& built) -> void {
    const std::uint32_t part = list.rows.owners[primitive];
    const std::uint64_t digest = digest_of(list, evaluation, part, primitive, source);
    if (built.digest != digest) {
        built = cache_of(list, evaluation, part, primitive, source);
        built.digest = digest;
    }
}

auto draw(List& list, State& state, Evaluation& evaluation, std::uint32_t primitive, Source source, const Look& look, CRhinoDisplayPipeline& pipeline) -> void {
    const std::uint32_t part = list.rows.owners[primitive];
    const RasmRhinoPrimitive& row = list.rows.primitives[primitive];
    PrimitiveCache& built = source == Source::Initial ? evaluation.ghosted[primitive] : evaluation.built[primitive];
    switch (row.kind) {
    case RasmRhinoPrimitiveKindGeometry:
        draw_cache(list, evaluation, primitive, built, look, pipeline);
        if (!dispatch(*list.rows.geometries[row.data.geometry.geometry],
                      false,
                      DrawVisit{
                          .pipeline = pipeline,
                          .built = built,
                          .look = look,
                          .fill = with_opacity(look.fill, look.opacity),
                          .stroke = with_opacity(look.stroke, look.opacity),
                          .ink = with_opacity(look.ink, look.opacity),
                          .similar = pipeline.ModelTransform().IsSimilarity() != 0,
                      })) {
            verbose_abort("geometry outside the drawn classes");
        }
        return;
    case RasmRhinoPrimitiveKindPoint: {
        const std::array<ON_3dPoint, 1> point{place_of(list, evaluation, part, row.data.point, source)};
        draw(pipeline, point, look);
        return;
    }
    case RasmRhinoPrimitiveKindSector:
    case RasmRhinoPrimitiveKindPath:
    case RasmRhinoPrimitiveKindRuler:
    case RasmRhinoPrimitiveKindShape:
        draw_cache(list, evaluation, primitive, built, look, pipeline);
        return;
    case RasmRhinoPrimitiveKindLabel: {
        const auto accepted = [primitive](const Candidate& held) { return held.claim == Claim::Label && held.primitive == primitive && held.verdict == Verdict::Accepted; };
        for (const Candidate& candidate : evaluation.candidates | std::views::filter(accepted)) {
            label(pipeline, built.runs[candidate.run], candidate, look, list.interaction.focused == part);
        }
        return;
    }
    case RasmRhinoPrimitiveKindImage:
        if (const CRhinoDisplayEngine* const engine = pipeline.Engine(); engine != nullptr) {
            const ON_3dPoint at = engine->WorldToScreen(true) * place_of(list, evaluation, part, row.data.image.at, Source::Current);
            const double half_width = 0.5 * evaluate(list, evaluation, part, row.data.image.width) * look.dpi;
            const double half_height = 0.5 * evaluate(list, evaluation, part, row.data.image.height) * look.dpi;
            blit(list,
                 state,
                 primitive,
                 pipeline,
                 ON_4fRect{static_cast<float>(at.x - half_width), static_cast<float>(at.y - half_height), static_cast<float>(at.x + half_width), static_cast<float>(at.y + half_height)},
                 look);
        }
        return;
    case RasmRhinoPrimitiveKindObject: {
        const CRhinoDoc* const document = pipeline.GeometrySource();
        if (const std::optional<const CRhinoObject&> object = object_of(document == nullptr ? std::nullopt : std::optional<const CRhinoDoc&>{*document}, row.data.object)) {
            const ON_Xform placed = pipeline.ModelTransform();
            const ON_Color stroke = with_opacity(look.stroke, look.opacity);
            pipeline.DrawObject(&*object, &placed, visible(stroke) ? stroke : ON_Color::UnsetColor);
        }
        return;
    }
    }
    unreachable_enumerator();
}

auto draw(CRhinoDisplayPipeline& pipeline, std::span<const ON_3dPoint> points, const Look& look) -> void {
    const std::expected<ERhinoPointStyle, Refusal> style = point_styles.decode(look.row.get().point_style);
    const Pen pen = pen_of(look);
    const auto dpi = static_cast<float>(look.dpi);
    const float diameter = static_cast<float>(look.extent) * dpi;
    const float inner = static_cast<float>(look.inner) * dpi;
    const ON_Color stroke = with_opacity(look.stroke, look.opacity);
    const ON_Color fill = with_opacity(look.fill, look.opacity);
    const int count = static_cast<int>(points.size());
    if (!style || points.empty()) {
        return;
    }
    if (pen.spread > 0.0F && visible(pen.halo)) {
        pipeline.DrawPoints(count, points.data(), *style, pen.halo, pen.halo, diameter + pen.spread, pen.width + pen.spread, std::max(inner - pen.spread, 0.0F), 0.0F, true, false);
    }
    if (visible(stroke) || visible(fill)) {
        pipeline.DrawPoints(count, points.data(), *style, stroke, fill, diameter, pen.width, inner, 0.0F, true, false);
    }
}

auto bounds_of(const List& list, Evaluation& evaluation, std::uint32_t primitive) -> ON_BoundingBox {
    const std::uint32_t part = list.rows.owners[primitive];
    const RasmRhinoPrimitive& row = list.rows.primitives[primitive];
    const PrimitiveCache& built = evaluation.built[primitive];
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
        return at(place_of(list, evaluation, part, row.data.point, Source::Current));
    case RasmRhinoPrimitiveKindLabel:
        return at(place_of(list, evaluation, part, row.data.label.at, Source::Current));
    case RasmRhinoPrimitiveKindImage:
        return at(place_of(list, evaluation, part, row.data.image.at, Source::Current));
    case RasmRhinoPrimitiveKindObject:
        return object_of(document_of(evaluation), row.data.object).transform([&](const CRhinoObject& object) { return join(drawn, object.BoundingBox()); }).value_or(drawn);
    case RasmRhinoPrimitiveKindSector:
    case RasmRhinoPrimitiveKindPath:
    case RasmRhinoPrimitiveKindRuler:
    case RasmRhinoPrimitiveKindShape:
        return drawn;
    }
    unreachable_enumerator();
}

auto distance_of(const List& list, Evaluation& evaluation, std::uint32_t primitive, const CRhinoViewport& viewport, ON_2dPoint pointer) -> std::optional<double> {
    const std::uint32_t part = list.rows.owners[primitive];
    const RasmRhinoPrimitive& row = list.rows.primitives[primitive];
    const PrimitiveCache& built = evaluation.built[primitive];
    const Placement& placement = evaluation.placements[part];
    const auto pickbox_radius = static_cast<double>(style_of(list, evaluation, list.rows.parts[part].style).pickbox_radius);
    const std::optional<CRhinoPickContext> context = pick_context_of(viewport, pointer, pickbox_radius * evaluation.dpi, placement);
    const auto picked = [&](auto pick) { return context.and_then(pick).transform([pickbox_radius](double normalized) { return normalized * pickbox_radius; }); };
    const auto traced = [&built](const CRhinoPickContext& held) {
        return std::ranges::fold_left(built.strokes, inside_fill(held, built) ? std::optional{0.0} : std::nullopt, [&held](std::optional<double> nearest, const Stroke& stroke) {
            return nearer(nearest, curve_hit(held, *stroke.curve));
        });
    };
    const auto reached = [&](ON_2dPoint min, ON_2dPoint max) {
        const double distance = ON_BoundingBox{ON_3dPoint{min.x, min.y, 0.0}, ON_3dPoint{max.x, max.y, 0.0}}.MinimumDistanceTo(ON_3dPoint{pointer.x, pointer.y, 0.0}) / evaluation.dpi;
        return distance <= pickbox_radius ? std::optional{distance} : std::nullopt;
    };
    switch (row.kind) {
    case RasmRhinoPrimitiveKindGeometry:
        return picked([&](const CRhinoPickContext& held) {
            return nearer(traced(held), dispatch(*list.rows.geometries[row.data.geometry.geometry], std::optional<double>{}, PickVisit{.context = held, .built = built}));
        });
    case RasmRhinoPrimitiveKindPoint:
        return picked([&](const CRhinoPickContext& held) { return point_hit(held, place_of(list, evaluation, part, row.data.point, Source::Current)); });
    case RasmRhinoPrimitiveKindSector:
    case RasmRhinoPrimitiveKindPath:
    case RasmRhinoPrimitiveKindRuler:
    case RasmRhinoPrimitiveKindShape:
        return picked(traced);
    case RasmRhinoPrimitiveKindLabel:
        return std::ranges::fold_left(
            evaluation.candidates | std::views::filter([primitive](const Candidate& held) { return held.claim == Claim::Label && held.primitive == primitive && held.verdict == Verdict::Accepted; }),
            std::optional<double>{},
            [&](std::optional<double> nearest, const Candidate& candidate) { return nearer(nearest, reached(candidate.min, candidate.max)); });
    case RasmRhinoPrimitiveKindImage: {
        ON_Xform screen;
        const ON_3dPoint at =
            viewport.VP().GetXform(ON::world_cs, ON::screen_cs, screen) ? screen * (placement.sized * place_of(list, evaluation, part, row.data.image.at, Source::Current)) : ON_3dPoint::UnsetPoint;
        const double half_width = 0.5 * evaluate(list, evaluation, part, row.data.image.width) * evaluation.dpi;
        const double half_height = 0.5 * evaluate(list, evaluation, part, row.data.image.height) * evaluation.dpi;
        return at.IsValid() ? reached(ON_2dPoint{at.x - half_width, at.y - half_height}, ON_2dPoint{at.x + half_width, at.y + half_height}) : std::nullopt;
    }
    case RasmRhinoPrimitiveKindObject:
        return picked([&](const CRhinoPickContext& held) {
            CRhinoObjRefArray hits;
            return object_of(document_of(evaluation), row.data.object).and_then([&](const CRhinoObject& object) { return object.Pick(held, hits) > 0 ? std::optional{0.0} : std::nullopt; });
        });
    }
    unreachable_enumerator();
}

auto snap(const List& list, Evaluation& evaluation, std::uint32_t primitive, const CRhinoObject& object, const CRhinoSnapContext& context, CRhinoSnapEvent& event) -> bool {
    const std::uint32_t part = list.rows.owners[primitive];
    const RasmRhinoPrimitive& row = list.rows.primitives[primitive];
    const PrimitiveCache& built = evaluation.built[primitive];
    const ON_Xform& placed = evaluation.placements[part].sized;
    const auto traced = [&] {
        return std::ranges::fold_left(built.strokes, false, [&](bool snapped, const Stroke& stroke) { return snap_curve(object, context, *stroke.curve, placed, event) || snapped; });
    };
    switch (row.kind) {
    case RasmRhinoPrimitiveKindShape:
        return RhCheckObjectSnapPoints(
            shape_of(row.data.shape.kind).snaps[normal_of(row.data.shape) == CRhinoWidgetGeometry::dn_none ? 0U : 1U], context, event, placed * std::bit_cast<ON_Xform>(row.data.shape.unit));
    case RasmRhinoPrimitiveKindPoint:
        return snap_point(object, context, placed * place_of(list, evaluation, part, row.data.point, Source::Current), event);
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
    unreachable_enumerator();
}

}
