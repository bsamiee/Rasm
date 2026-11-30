#include <rasm/rhino/modeling.h>

#include <algorithm>
#include <bit>
#include <cmath>
#include <cstddef>
#include <expected>
#include <functional>
#include <memory>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "../scripting/handles.hpp"
#include "../scripting/interop.hpp"

// --- [MODELS] --------------------------------------------------------------------------

namespace rasm::rhino {

static_assert(Mirrors<RasmRhinoRadiusSplineData, MakeRadiusSplineData> && offsetof(RasmRhinoRadiusSplineData, t) == offsetof(MakeRadiusSplineData, m_t)
              && offsetof(RasmRhinoRadiusSplineData, distance) == offsetof(MakeRadiusSplineData, m_distance));

}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace rasm::rhino {

namespace {

auto closed_of(RasmRhinoCurveForm form) noexcept -> std::expected<bool, Refusal> {
    switch (form) {
    case RasmRhinoCurveFormOpen:
        return false;
    case RasmRhinoCurveFormClosed:
        return true;
    }
    return std::unexpected{Refusal::Invalid};
}

auto radius_spline(const ON_Interval& domain, std::span<const RasmRhinoRadiusSplineData> data, bool closed) -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    if (data.size() < 2 || !std::in_range<int>(data.size())) {
        return std::unexpected{Refusal::Outside};
    }
    if (!domain.IsValid() || !std::ranges::all_of(data, [](const RasmRhinoRadiusSplineData& entry) { return std::isfinite(entry.t) && std::isfinite(entry.distance); })
        || std::ranges::adjacent_find(data, std::ranges::greater_equal{}, &RasmRhinoRadiusSplineData::t) != data.end()) {
        return std::unexpected{Refusal::Invalid};
    }
    const auto converted = data | std::views::transform([](const RasmRhinoRadiusSplineData& entry) { return std::bit_cast<MakeRadiusSplineData>(entry); }) | std::ranges::to<std::vector>();
    ON_SimpleArray<MakeRadiusSplineData> distances{converted.size()};
    distances.Append(static_cast<int>(converted.size()), converted.data());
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
    ON_SimpleArray<double> spine{parameters.size()};
    spine.Append(static_cast<int>(parameters.size()), parameters.data());
    std::unique_ptr<ON_NurbsCurve> offset{parameters.empty() ? RhinoOffsetCurveNormal(&surface, &curve, &heights) : RhinoOffsetCurveNormal(&surface, &curve, spine, &heights)};
    return offset != nullptr ? std::expected<std::unique_ptr<ON_Geometry>, Refusal>{std::move(offset)} : std::unexpected{Refusal::Declined};
}

}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

RasmRhinoStatus
rasm_rhino_modeling_radius_spline(RasmRhinoInterval domain, const RasmRhinoRadiusSplineData* _Nullable data, size_t count, RasmRhinoCurveForm form, void* _Nullable* _Nonnull spline) noexcept {
#pragma clang unsafe_buffer_usage begin
    const std::span<const RasmRhinoRadiusSplineData> entries{data, count};
#pragma clang unsafe_buffer_usage end
    return rasm::rhino::status_of(rasm::rhino::closed_of(form).and_then([domain, entries](bool closed) { return rasm::rhino::radius_spline(std::bit_cast<ON_Interval>(domain), entries, closed); }),
                                  *spline);
}

RasmRhinoStatus rasm_rhino_modeling_offset_normal(
    const void* _Nonnull surface, const void* _Nonnull curve, const void* _Nonnull heights, const double* _Nullable parameters, size_t count, void* _Nullable* _Nonnull offset) noexcept {
#pragma clang unsafe_buffer_usage begin
    const std::span<const double> spine{parameters, count};
#pragma clang unsafe_buffer_usage end
    const auto base = rasm::rhino::cast<ON_Surface>(*static_cast<const ON_Geometry*>(surface));
    const auto path = rasm::rhino::cast<ON_NurbsCurve>(*static_cast<const ON_Geometry*>(curve));
    const auto height = rasm::rhino::cast<ON_NurbsCurve>(*static_cast<const ON_Geometry*>(heights));
    return rasm::rhino::status_of(base && path && height ? rasm::rhino::offset_normal(*base, *path, *height, spine)
                                                         : std::expected<std::unique_ptr<ON_Geometry>, rasm::rhino::Refusal>{std::unexpected{rasm::rhino::Refusal::Mismatched}},
                                  *offset);
}
