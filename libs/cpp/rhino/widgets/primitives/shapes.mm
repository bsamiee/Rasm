#include "shapes.hpp"

#include <magic_enum/magic_enum_flags.hpp>

#include <array>
#include <bit>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <utility>
#include <vector>

#include "primitives.hpp"
#include "rhino/enumerations.hpp"
#include "rhino/geometry.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/rows.hpp"
#include "strokes.hpp"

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

}

// --- [CURVES]

auto build_shape(const rhino_shape& shape) -> Primitive_cache {
    Recorder recorder;
    return Shape_source{shape}.AddToDrawCache(recorder, std::bit_cast<ON_Xform>(shape.unit), ON_nil_uuid) ? Primitive_cache{.strokes = std::move(recorder).take()} : Primitive_cache{};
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

}
