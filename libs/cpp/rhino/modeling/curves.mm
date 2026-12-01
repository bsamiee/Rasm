#include <algorithm>
#include <bit>
#include <expected>
#include <functional>
#include <memory>
#include <span>
#include <utility>

#include "rhino/modeling/geometry.hpp"
#include "rhino/modeling/modeling.h"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::modeling {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto make_radius_spline(const ON_Interval& domain, std::span<const RasmRhinoRadiusSplineData> data, bool closed) -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    if (data.empty() || !std::in_range<int>(data.size())) {
        return std::unexpected{Refusal::Outside};
    }
    if (!domain.IsIncreasing() || !std::ranges::all_of(data, [](const RasmRhinoRadiusSplineData& entry) { return ON_IsValid(entry.t) && ON_IsValid(entry.distance); })
        || std::ranges::adjacent_find(data, std::ranges::greater_equal{}, &RasmRhinoRadiusSplineData::t) != data.end()) {
        return std::unexpected{Refusal::Invalid};
    }
    return adopt(std::unique_ptr<ON_Geometry>{
        RhinoMakeRadiusSpline(domain, simple_array_of(data, [](const RasmRhinoRadiusSplineData& entry) { return MakeRadiusSplineData{.m_t = entry.t, .m_distance = entry.distance}; }), closed)});
}

auto offset_normal(const ON_Surface& surface, const ON_NurbsCurve& curve, const ON_NurbsCurve& heights, std::span<const double> parameters) -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    const ON_Interval domain = curve.Domain();
    if (curve.Dimension() != 3 || heights.Dimension() != 1 || heights.Domain() != domain || (!parameters.empty() && std::cmp_not_equal(parameters.size(), curve.CVCount()))) {
        return std::unexpected{Refusal::Mismatched};
    }
    if (!std::ranges::all_of(parameters, [&domain](double parameter) { return domain.Includes(parameter); })) {
        return std::unexpected{Refusal::Outside};
    }
    return adopt(
        std::unique_ptr<ON_Geometry>{parameters.empty() ? RhinoOffsetCurveNormal(&surface, &curve, &heights) : RhinoOffsetCurveNormal(&surface, &curve, simple_array_of(parameters), &heights)});
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus
rasm_rhino_modeling_radius_spline_make(RasmRhinoInterval domain, const RasmRhinoRadiusSplineData* _Nullable data, size_t count, RasmRhinoCurveForm form, void* _Nullable* _Nonnull spline) noexcept {
    return status_of(build_from(std::bind_front(make_radius_spline, std::bit_cast<ON_Interval>(domain)), elements_of(data, count), boolean_of<RasmRhinoCurveFormOpen, RasmRhinoCurveFormClosed>(form))
                         .and_then(std::identity{}),
                     *spline);
}

extern "C" RasmRhinoStatus rasm_rhino_modeling_curve_offset_normal(
    const void* _Nonnull surface, const void* _Nonnull curve, const void* _Nonnull heights, const double* _Nullable parameters, size_t count, void* _Nullable* _Nonnull offset) noexcept {
    return status_of(build_from(offset_normal,
                                cast<ON_Surface>(*static_cast<const ON_Geometry*>(surface)),
                                cast<ON_NurbsCurve>(*static_cast<const ON_Geometry*>(curve)),
                                cast<ON_NurbsCurve>(*static_cast<const ON_Geometry*>(heights)),
                                elements_of(parameters, count))
                         .and_then(std::identity{}),
                     *offset);
}

}
