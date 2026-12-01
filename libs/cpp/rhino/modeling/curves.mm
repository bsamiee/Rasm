#include <algorithm>
#include <bit>
#include <cmath>
#include <cstddef>
#include <expected>
#include <functional>
#include <memory>
#include <span>
#include <utility>

#include "modeling/modeling.h"
#include "runtime/handles.hpp"
#include "runtime/interop.hpp"

namespace rasm::rhino::modeling {

// --- [MODELS] --------------------------------------------------------------------------

static_assert(Mirrors<RasmRhinoRadiusSplineData, MakeRadiusSplineData> && offsetof(RasmRhinoRadiusSplineData, t) == offsetof(MakeRadiusSplineData, m_t)
              && offsetof(RasmRhinoRadiusSplineData, distance) == offsetof(MakeRadiusSplineData, m_distance));

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto radius_spline(const ON_Interval& domain, std::span<const RasmRhinoRadiusSplineData> data, bool closed) -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    if (data.size() < 2 || !std::in_range<int>(data.size())) {
        return std::unexpected{Refusal::Outside};
    }
    if (!domain.IsValid() || !std::ranges::all_of(data, [](const RasmRhinoRadiusSplineData& entry) { return std::isfinite(entry.t) && std::isfinite(entry.distance); })
        || std::ranges::adjacent_find(data, std::ranges::greater_equal{}, &RasmRhinoRadiusSplineData::t) != data.end()) {
        return std::unexpected{Refusal::Invalid};
    }
    const auto distances = simple_array_of(data, [](const RasmRhinoRadiusSplineData& entry) { return std::bit_cast<MakeRadiusSplineData>(entry); });
    std::unique_ptr<ON_NurbsCurve> spline{RhinoMakeRadiusSpline(domain, distances, closed)};
    return spline != nullptr ? std::expected<std::unique_ptr<ON_Geometry>, Refusal>{std::move(spline)} : std::unexpected{Refusal::Declined};
}

auto offset_normal(const ON_Surface& surface, const ON_NurbsCurve& curve, const ON_NurbsCurve& heights, std::span<const double> parameters) -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    const ON_Interval domain = curve.Domain();
    if (heights.Dimension() != 1 || heights.Domain() != domain) {
        return std::unexpected{Refusal::Mismatched};
    }
    if (!std::in_range<int>(parameters.size()) || !std::ranges::all_of(parameters, [&domain](double parameter) { return domain.Includes(parameter); })) {
        return std::unexpected{Refusal::Outside};
    }
    const auto spine = simple_array_of(parameters);
    std::unique_ptr<ON_NurbsCurve> offset{parameters.empty() ? RhinoOffsetCurveNormal(&surface, &curve, &heights) : RhinoOffsetCurveNormal(&surface, &curve, spine, &heights)};
    return offset != nullptr ? std::expected<std::unique_ptr<ON_Geometry>, Refusal>{std::move(offset)} : std::unexpected{Refusal::Declined};
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus
rasm_rhino_modeling_radius_spline_make(RasmRhinoInterval domain, const RasmRhinoRadiusSplineData* _Nullable data, size_t count, RasmRhinoCurveForm form, void* _Nullable* _Nonnull spline) noexcept {
    return status_of(elements_of(data, count).and_then([domain, form](std::span<const RasmRhinoRadiusSplineData> entries) {
        return boolean_of<RasmRhinoCurveFormOpen, RasmRhinoCurveFormClosed>(form).and_then(
            [domain, entries](bool closed) { return radius_spline(std::bit_cast<ON_Interval>(domain), entries, closed); });
    }),
                     *spline);
}

extern "C" RasmRhinoStatus rasm_rhino_modeling_curve_offset_normal(
    const void* _Nonnull surface, const void* _Nonnull curve, const void* _Nonnull heights, const double* _Nullable parameters, size_t count, void* _Nullable* _Nonnull offset) noexcept {
    const auto base = cast<ON_Surface>(*static_cast<const ON_Geometry*>(surface));
    const auto path = cast<ON_NurbsCurve>(*static_cast<const ON_Geometry*>(curve));
    const auto height = cast<ON_NurbsCurve>(*static_cast<const ON_Geometry*>(heights));
    return status_of(base && path && height ? elements_of(parameters, count).and_then([&base, &path, &height](std::span<const double> spine) { return offset_normal(*base, *path, *height, spine); })
                                            : std::expected<std::unique_ptr<ON_Geometry>, Refusal>{std::unexpected{Refusal::Mismatched}},
                     *offset);
}

}
