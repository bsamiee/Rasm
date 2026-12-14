#include <algorithm>
#include <bit>
#include <cstddef>
#include <expected>
#include <memory>
#include <ranges>
#include <span>
#include <utility>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/core/status.hpp"
#include "rhino/modeling/modeling.h"

namespace rasm::rhino::modeling {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto offset_normal(const ON_Surface& surface, const ON_NurbsCurve& curve, std::span<const rasm_rhino_radius_spline_data> heights) -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    const auto domain = curve.Domain();
    return require(!heights.empty() && std::in_range<int>(heights.size()), Refusal::out_of_range)
        .and_then([&] {
            return require(std::ranges::all_of(heights, [](const rasm_rhino_radius_spline_data& height) { return ON_IsValid(height.t) && ON_IsValid(height.distance); })
                               && std::ranges::adjacent_find(heights, std::ranges::greater_equal{}, &rasm_rhino_radius_spline_data::t) == heights.end(),
                Refusal::invalid);
        })
        .and_then([&] { return require(curve.Dimension() == 3 && domain.Includes(heights.front().t) && domain.Includes(heights.back().t), Refusal::mismatched); })
        .and_then([&] { return simple_array_of(heights, [](const rasm_rhino_radius_spline_data& height) { return MakeRadiusSplineData{.m_t = height.t, .m_distance = height.distance}; }); })
        .and_then([&](const ON_SimpleArray<MakeRadiusSplineData>& data) -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
            const std::unique_ptr<const ON_NurbsCurve> spline{RhinoMakeRadiusSpline(domain, data, curve.IsClosed())};
            return require(spline != nullptr, Refusal::declined)
                .and_then([&] { return require(spline->Domain() == domain, Refusal::mismatched); })
                .and_then([&] {
                    ON_SimpleArray<double> stations;
                    return require(stations.Reserve(heights.size() + static_cast<std::size_t>(curve.CVCount())) != nullptr, Refusal::out_of_memory).transform([&] {
                        std::ranges::for_each(heights, [&](const rasm_rhino_radius_spline_data& height) { stations.Append(height.t); });
                        std::ranges::for_each(std::views::indices(curve.CVCount()), [&](int index) {
                            const auto parameter = curve.GrevilleAbcissa(index);
                            stations.Append(domain.Includes(parameter) ? 1 : 0, &parameter);
                        });
                        std::ranges::sort(stations);
                        stations.SetCount(static_cast<int>(std::ranges::distance(stations.begin(), std::ranges::unique(stations).begin())));
                        return std::move(stations);
                    });
                })
                .and_then([&](const ON_SimpleArray<double>& stations) { return adopt(std::unique_ptr<ON_Geometry>{RhinoOffsetCurveNormal(&surface, &curve, stations, spline.get())}); });
        });
}

auto reflection_planes(const ON_NurbsCurve& curve, double tolerance, double angle, ON_SimpleArray<ON_Plane>& planes) -> std::expected<void, Refusal> {
    ON_SimpleArray<ON_PlaneEquation> equations;
    const int found = ON_Symmetry::FindNurbsCurveReflectionSymmetries(curve, tolerance, angle, equations);
    return require(found == equations.Count(), Refusal::failed).and_then([&] {
        return assign_range(planes, equations, [](const ON_PlaneEquation& equation) { return ON_Plane{equation}; });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_modeling_curve_offset_normal(
    const void* surface, const void* curve, const rasm_rhino_radius_spline_data* _Nullable heights, size_t count, void* _Nullable* _Nonnull offset) noexcept {
    return boundary(
        borrowed(offset), [surface, curve, heights, count] { return build_from(offset_normal, geometry_of<ON_Surface>(surface), geometry_of<ON_NurbsCurve>(curve), elements_of(heights, count)); });
}

extern "C" rasm_rhino_status rasm_rhino_modeling_curve_symmetry_read(const void* curve, double tolerance, double angle_tolerance, void* planes) noexcept {
    return boundary(
        [=](ON_SimpleArray<ON_Plane>& out) {
            return build_from([&](const ON_NurbsCurve& source, double tol, double angle) { return reflection_planes(source, tol, angle, out); },
                geometry_of<ON_NurbsCurve>(curve),
                positive(tolerance),
                positive(angle_tolerance));
        },
        borrowed(static_cast<ON_SimpleArray<ON_Plane>*>(planes)));
}

extern "C" rasm_rhino_status rasm_rhino_modeling_curve_symmetry_set(
    const void* curve, rasm_rhino_plane plane, double radius, double tolerance, bool rotate, void* _Nullable* _Nonnull result) noexcept {
    return boundary(borrowed(result), [=] {
        return build_from(
            [&](const ON_NurbsCurve& source, const ON_Plane& axis, double tol) {
                return modify(std::unique_ptr<ON_NurbsCurve>{ON_NurbsCurve::New(source)}, [&](ON_NurbsCurve& made) {
                    return rotate ? ON_Symmetry::MakeNurbsCurveRotationSymmetric(
                                        axis, std::bit_cast<std::uint64_t>(radius) == std::bit_cast<std::uint64_t>(ON_UNSET_VALUE) ? ON_DBL_QNAN : radius, tol, made)
                                  : ON_Symmetry::MakeNurbsCurveReflectionSymmetric(axis.plane_equation, tol, made);
                });
            },
            geometry_of<ON_NurbsCurve>(curve),
            plane_of(plane),
            positive(tolerance));
    });
}

}
