#include "rhino/modeling/curves.h"

#include <magic_enum/magic_enum.hpp>
#include <rhinoSdkOverlap.h>

#include <algorithm>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

namespace rhino::modeling {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr values::Correspondence overlap_modes{
    values::Row{.encoded = rasm_rhino_overlap_mode_whole_curves, .decoded = RhinoOverlapMode::WholeCurves},
    values::Row{.encoded = rasm_rhino_overlap_mode_segments, .decoded = RhinoOverlapMode::Segments},
    values::Row{.encoded = rasm_rhino_overlap_mode_partial, .decoded = RhinoOverlapMode::Partial}
};

// --- [MODELS] --------------------------------------------------------------------------

struct Fate_rows {
    std::vector<rasm_rhino_component_index> segments;
    std::unique_ptr<ON_Curve> replacement;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [EDITS]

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
                .and_then([&] { return values::simple_array_of(heights, &rasm_rhino_height::parameter); })
                .and_then([&](ON_SimpleArray<double> stations) {
                    std::ranges::for_each(std::views::indices(curve.CVCount()), [&](int index) {
                        const auto parameter = curve.GrevilleAbcissa(index);
                        stations.Append(domain.Includes(parameter) ? 1 : 0, &parameter);
                    });
                    return values::require(stations.QuickSortAndRemoveDuplicates(ON_CompareIncreasing<double>), values::Rhino_error::failed).transform([&] { return std::move(stations); });
                })
                .and_then([&](const ON_SimpleArray<double>& stations) { return values::adopt(std::unique_ptr<ON_Geometry>{RhinoOffsetCurveNormal(&surface, &curve, stations, spline.get())}); });
        });
}

auto reflection_planes(const ON_NurbsCurve& curve, double tolerance, double angle) -> std::expected<ON_SimpleArray<ON_Plane>, values::Rhino_error> {
    ON_SimpleArray<ON_PlaneEquation> equations;
    const int found = ON_Symmetry::FindNurbsCurveReflectionSymmetries(curve, tolerance, angle, equations);
    return values::require(found == equations.Count(), values::Rhino_error::failed).and_then([&] {
        return values::simple_array_of(equations, [](const ON_PlaneEquation& equation) static { return ON_Plane{equation}; });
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

// --- [OVERLAPS]

auto overlaps(const ON_SimpleArray<const ON_Geometry*>& geometries, const rasm_rhino_overlap& options, const rasm_rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    const ON_SimpleArray<const ON_Geometry*> unlocked;
    const auto* const locked = static_cast<const ON_SimpleArray<const ON_Geometry*>*>(options.locked);
    values::Cancellation cancellation{options.cancellation};
    return values::build_from(
        [&](const ON_Plane& plane, double tolerance, RhinoOverlapMode mode) {
            const auto stop = cancellation.terminator();
            auto* const cancel = stop ? &*stop : nullptr;
            ON_ClassArray<CRhinoOverlapFate> fates;
            const bool found = RhinoGetOverlaps(geometries, plane, tolerance, mode, locked == nullptr ? unlocked : *locked, options.locked_alone, fates, cancel);
            return values::require(!ON_Terminator::TerminationRequested(cancel), values::Rhino_error::declined).transform([&] {
                const auto overlapped = fates | std::views::take(found ? fates.Count() : 0);
                auto held = overlapped | std::views::transform([](const CRhinoOverlapFate& fate) {
                    return Fate_rows{
                        .segments = fate.m_dead_segments | std::views::transform([](const ON_COMPONENT_INDEX& index) static {
                            return std::bit_cast<rasm_rhino_component_index>(index);
                        }) | std::ranges::to<std::vector>(),
                        .replacement = std::unique_ptr<ON_Curve>{values::borrowed(fate.Replacement()).transform(&ON_Curve::DuplicateCurve).value_or(nullptr)}
                    };
                }) | std::ranges::to<std::vector>();
                values::deliver(receiver,
                    std::views::zip_transform(
                        [](const CRhinoOverlapFate& fate, const Fate_rows& rows) static {
                            return rasm_rhino_overlap_fate{
                                .segments = rows.segments.data(),
                                .segment_count = rows.segments.size(),
                                .replacement = rows.replacement.get(),
                                .object = fate.m_object_index,
                                .entire = fate.m_entire,
                                .reserved = {}
                            };
                        },
                        overlapped,
                        held)
                        | std::ranges::to<std::vector>());
                std::ranges::for_each(held, [](Fate_rows& rows) static { const auto* const _ = rows.replacement.release(); });
            });
        },
        values::plane_of(options.plane),
        values::positive(options.tolerance),
        overlap_modes.decode(options.mode));
}

// --- [SURFACE_CURVES]

auto solve(const ON_Surface& surface, std::span<const rasm_rhino_surface_node> nodes, std::span<const double> tolerances, std::int32_t levels, bool periodic)
    -> std::expected<std::vector<rasm_rhino_surface_node>, values::Rhino_error> {
    return values::require(nodes.size() >= 2U && nodes.front().fixed && nodes.back().fixed
                               && std::ranges::all_of(nodes, [](const rasm_rhino_surface_node& node) static { return ON_IsValid(node.uv.x) && ON_IsValid(node.uv.y) && ON_IsValid(node.parameter); })
                               && std::ranges::all_of(tolerances, [](double tolerance) static { return ON_IsValid(tolerance); })
                               && std::ranges::adjacent_find(nodes, std::ranges::greater_equal{}, &rasm_rhino_surface_node::parameter) == nodes.end(),
        values::Rhino_error::invalid)
        .and_then([&] {
            return values::require(levels >= 1 && nodes.size() - 1U <= std::size_t{std::numeric_limits<int>::max()} >> static_cast<unsigned int>(std::min(levels, std::numeric_limits<int>::digits)),
                values::Rhino_error::out_of_range);
        })
        .and_then([&] {
            const auto fixed = std::views::indices(static_cast<int>(nodes.size()))
                               | std::views::filter([&](int position) { return nodes[static_cast<std::size_t>(position)].fixed; })
                               | std::ranges::to<std::vector>();
            return values::build_from(
                [&](ON_SimpleArray<ON_2dPoint> points, ON_SimpleArray<int> index, ON_SimpleArray<double> parameters, ON_SimpleArray<double> accuracies) {
                    return values::require(RhinoCurveOnSurfaceSolver(surface, points, index, parameters, accuracies, periodic, levels), values::Rhino_error::declined).transform([&] {
                        return std::views::zip(std::views::indices(points.Count()), points, parameters) | std::views::transform([&](const auto& solved) {
                            const auto& [position, point, parameter] = solved;
                            return rasm_rhino_surface_node{.uv = {.x = point.x, .y = point.y}, .parameter = parameter, .fixed = std::ranges::binary_search(index, position), .reserved = {}};
                        }) | std::ranges::to<std::vector>();
                    });
                },
                values::simple_array_of(nodes, [](const rasm_rhino_surface_node& node) static { return ON_2dPoint{node.uv.x, node.uv.y}; }),
                values::simple_array_of(fixed),
                values::simple_array_of(nodes, &rasm_rhino_surface_node::parameter),
                tolerances.empty() ? values::simple_array_of(std::views::repeat(0.0, static_cast<std::size_t>(levels))) : values::simple_array_of(tolerances));
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [EDITS]

extern "C" rasm_rhino_status rasm_rhino_curve_edit_apply(const void* curve, const rasm_rhino_curve_edit* edit, void* _Nullable* _Nonnull result) noexcept {
    return values::boundary(
        values::borrowed(result),
        [curve](const rasm_rhino_curve_edit& stated) { return values::build_from([&stated](const ON_NurbsCurve& source) { return perform_edit(source, stated); }, values::as<ON_NurbsCurve>(curve)); },
        values::borrowed(edit));
}

extern "C" rasm_rhino_status rasm_rhino_curve_symmetry_read(const void* curve, double tolerance, double angle_tolerance, rasm_rhino_rows planes) noexcept {
    return values::boundary([=] {
        return values::build_from(
            [&](const ON_NurbsCurve& source, double accuracy, double angle) {
                return reflection_planes(source, accuracy, angle).transform([&](const ON_SimpleArray<ON_Plane>& mirrors) { values::deliver(planes, mirrors); });
            },
            values::as<ON_NurbsCurve>(curve),
            values::positive(tolerance),
            values::positive(angle_tolerance));
    });
}

// --- [OVERLAPS]

extern "C" rasm_rhino_status rasm_rhino_overlaps_read(const void* geometries, const rasm_rhino_overlap* options, rasm_rhino_rows fates) noexcept {
    return values::boundary(std::bind_back(overlaps, fates), values::borrowed(static_cast<const ON_SimpleArray<const ON_Geometry*>*>(geometries)), values::borrowed(options));
}

// --- [SURFACE_CURVES]

extern "C" rasm_rhino_status rasm_rhino_surface_curve_solve(
    const void* surface, const rasm_rhino_surface_node* nodes, size_t count, const double* _Nullable tolerances, int32_t levels, bool periodic, rasm_rhino_rows solved) noexcept {
    return values::boundary([=] {
        return values::build_from(
            [&](const ON_Surface& base, std::span<const rasm_rhino_surface_node> rough, std::span<const double> accuracies) {
                return solve(base, rough, accuracies, levels, periodic).transform([&](const std::vector<rasm_rhino_surface_node>& refined) { values::deliver(solved, refined); });
            },
            values::as<ON_Surface>(surface),
            values::elements_of(nodes, count),
            values::elements_of(tolerances, tolerances == nullptr ? std::size_t{} : static_cast<std::size_t>(levels)));
    });
}

}
