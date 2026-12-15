#include "rhino/modeling/curves/edits.h"

#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <memory>
#include <ranges>
#include <span>
#include <utility>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"

namespace rhino::modeling {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto offset_normal(const ON_Surface& surface, const ON_NurbsCurve& curve, std::span<const rasm_rhino_height> heights) -> std::expected<std::unique_ptr<ON_Geometry>, values::Rhino_error> {
    const auto domain = curve.Domain();
    return values::require(!heights.empty() && std::in_range<int>(heights.size()), values::Rhino_error::out_of_range)
        .and_then([&] {
            return values::require(std::ranges::all_of(heights, [](const rasm_rhino_height& height) { return ON_IsValid(height.parameter) && ON_IsValid(height.distance); })
                                       && std::ranges::adjacent_find(heights, std::ranges::greater_equal{}, &rasm_rhino_height::parameter) == heights.end(),
                values::Rhino_error::invalid);
        })
        .and_then([&] { return values::require(curve.Dimension() == 3 && domain.Includes(heights.front().parameter) && domain.Includes(heights.back().parameter), values::Rhino_error::mismatched); })
        .and_then([&] { return values::simple_array_of(heights, [](const rasm_rhino_height& height) { return MakeRadiusSplineData{.m_t = height.parameter, .m_distance = height.distance}; }); })
        .and_then([&](const ON_SimpleArray<MakeRadiusSplineData>& data) -> std::expected<std::unique_ptr<ON_Geometry>, values::Rhino_error> {
            const std::unique_ptr<const ON_NurbsCurve> spline{RhinoMakeRadiusSpline(domain, data, curve.IsClosed())};
            return values::require(spline != nullptr, values::Rhino_error::declined)
                .and_then([&] { return values::require(spline->Domain() == domain, values::Rhino_error::mismatched); })
                .and_then([&] {
                    ON_SimpleArray<double> stations;
                    return values::require(stations.Reserve(heights.size() + static_cast<std::size_t>(curve.CVCount())) != nullptr, values::Rhino_error::out_of_memory).transform([&] {
                        std::ranges::for_each(heights, [&](const rasm_rhino_height& height) { stations.Append(height.parameter); });
                        std::ranges::for_each(std::views::indices(curve.CVCount()), [&](int index) {
                            const auto parameter = curve.GrevilleAbcissa(index);
                            stations.Append(domain.Includes(parameter) ? 1 : 0, &parameter);
                        });
                        std::ranges::sort(stations);
                        stations.SetCount(static_cast<int>(std::ranges::distance(stations.begin(), std::ranges::unique(stations).begin())));
                        return std::move(stations);
                    });
                })
                .and_then([&](const ON_SimpleArray<double>& stations) { return values::adopt(std::unique_ptr<ON_Geometry>{RhinoOffsetCurveNormal(&surface, &curve, stations, spline.get())}); });
        });
}

auto perform_edit(const ON_NurbsCurve& curve, const rasm_rhino_curve_edit& edit) -> std::expected<std::unique_ptr<ON_Geometry>, values::Rhino_error> {
    return values::visit_enumerator(edit.kind,
        values::Overloaded{
            [&](magic_enum::enum_constant<rasm_rhino_curve_edit_kind_offset_normal>) {
                const auto& [surface, heights, height_count] = edit.data.offset;
                return values::build_from([&](const ON_Surface& base, std::span<const rasm_rhino_height> stations) { return offset_normal(base, curve, stations); },
                    values::as<ON_Surface>(surface),
                    values::elements_of(heights, height_count));
            },
            [&](magic_enum::enum_constant<rasm_rhino_curve_edit_kind_symmetrize>) {
                const auto& [plane, radius, tolerance, rotate, _] = edit.data.symmetrize;
                return values::build_from(
                    [&](const ON_Plane& axis, double accuracy) {
                        return values::modify(std::unique_ptr<ON_NurbsCurve>{ON_NurbsCurve::New(curve)}, [&](ON_NurbsCurve& made) {
                            return rotate ? ON_Symmetry::MakeNurbsCurveRotationSymmetric(
                                                axis, std::bit_cast<std::uint64_t>(radius) == std::bit_cast<std::uint64_t>(ON_UNSET_VALUE) ? ON_DBL_QNAN : radius, accuracy, made)
                                          : ON_Symmetry::MakeNurbsCurveReflectionSymmetric(axis.plane_equation, accuracy, made);
                        });
                    },
                    values::plane_of(plane),
                    values::positive(tolerance));
            }
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_curve_edit_apply(const void* curve, const rasm_rhino_curve_edit* edit, void* _Nullable* _Nonnull result) noexcept {
    return values::boundary(
        values::borrowed(result),
        [curve](const rasm_rhino_curve_edit& stated) { return values::build_from([&stated](const ON_NurbsCurve& source) { return perform_edit(source, stated); }, values::as<ON_NurbsCurve>(curve)); },
        values::borrowed(edit));
}

}
