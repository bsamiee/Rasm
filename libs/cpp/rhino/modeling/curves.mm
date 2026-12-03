#include <algorithm>
#include <expected>
#include <functional>
#include <memory>
#include <span>
#include <utility>

#include "rhino/modeling/modeling.h"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::modeling {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto offset_normal(const ON_Surface& surface, const ON_NurbsCurve& curve, std::span<const RasmRhinoRadiusSplineData> heights) -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    if (heights.empty() || !std::in_range<int>(heights.size())) {
        return std::unexpected{Refusal::OutOfRange};
    }
    if (!std::ranges::all_of(heights, [](const RasmRhinoRadiusSplineData& height) { return ON_IsValid(height.t) && ON_IsValid(height.distance); })
        || std::ranges::adjacent_find(heights, std::ranges::greater_equal{}, &RasmRhinoRadiusSplineData::t) != heights.end()) {
        return std::unexpected{Refusal::Invalid};
    }
    const std::unique_ptr<const ON_NurbsCurve> spline{RhinoMakeRadiusSpline(
        curve.Domain(), simple_array_of(heights, [](const RasmRhinoRadiusSplineData& height) { return MakeRadiusSplineData{.m_t = height.t, .m_distance = height.distance}; }), curve.IsClosed())};
    return spline == nullptr                                              ? std::unexpected{Refusal::Declined}
           : curve.Dimension() != 3 || spline->Domain() != curve.Domain() ? std::unexpected{Refusal::Mismatched}
                                                                          : adopt(std::unique_ptr<ON_Geometry>{RhinoOffsetCurveNormal(&surface, &curve, spline.get())});
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus
rasm_rhino_modeling_curve_offset_normal(const void* surface, const void* curve, const RasmRhinoRadiusSplineData* _Nullable heights, size_t count, void* _Nullable* _Nonnull offset) noexcept {
    return status_of(build_from(offset_normal, geometry_of<ON_Surface>(surface), geometry_of<ON_NurbsCurve>(curve), elements_of(heights, count)), *offset);
}

}
