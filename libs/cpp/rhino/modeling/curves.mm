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
#include <optional>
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

auto lifted(const ON_Surface& surface, const ON_NurbsCurve& path, const ON_NurbsCurve& heights, double parameter) -> std::expected<ON_3dPoint, values::Rhino_error> {
    ON_2dPoint foot{ON_2dPoint::NanPoint};
    ON_3dPoint base;
    ON_3dVector normal;
    return values::require(surface.GetClosestPoint(path.PointAt(parameter), &foot.x, &foot.y) && surface.EvNormal(foot.x, foot.y, base, normal), values::Rhino_error::declined).transform([&] {
        return base + normal * heights.PointAt(parameter).x;
    });
}

auto offset_within(const ON_Surface& surface, ON_NurbsCurve path, const ON_NurbsCurve& heights, std::span<const rasm_rhino_height> stations, double tolerance)
    -> std::expected<std::unique_ptr<ON_Geometry>, values::Rhino_error> {
    return values::simple_array_of(std::views::indices(path.CVCount()), [&path](int index) { return path.GrevilleAbcissa(index); }).and_then([&](const ON_SimpleArray<double>& abscissae) {
        std::unique_ptr<ON_NurbsCurve> offset{RhinoOffsetCurveNormal(&surface, &path, abscissae, &heights)};
        const auto deviates = [&](auto probes) {
            return std::ranges::fold_left(probes, std::expected<bool, values::Rhino_error>{false}, [&](std::expected<bool, values::Rhino_error> held, double parameter) {
                return std::move(held).and_then([&](bool off) {
                    return off ? std::expected<bool, values::Rhino_error>{true}
                               : lifted(surface, path, heights, parameter).transform([&](const ON_3dPoint& exact) { return exact.DistanceTo(offset->PointAt(parameter)) > tolerance; });
                });
            });
        };
        return values::require(offset != nullptr, values::Rhino_error::declined)
            .and_then([&] {
                return values::filled(std::vector<double>(static_cast<std::size_t>(path.SpanCount()) + 1U), values::Rhino_error::failed, [&path](std::vector<double>& knots) {
                    return path.GetSpanVector(knots.data());
                });
            })
            .and_then([&](const std::vector<double>& knots) {
                return values::traverse(knots | std::views::adjacent_transform<2>([](double start, double end) static { return ON_Interval{start, end}; }), [&](const ON_Interval& span) {
                    return deviates(std::views::iota(1, path.Order()) | std::views::transform([&](int share) { return span.ParameterAt(static_cast<double>(share) / path.Order()); }))
                        .and_then([&](bool off) {
                            return off ? std::expected<bool, values::Rhino_error>{true}
                                       : deviates(stations | std::views::transform(&rasm_rhino_height::parameter) | std::views::filter([&span](double parameter) { return span.Includes(parameter); }));
                        })
                        .transform([&span](bool off) { return off ? std::optional{span.Mid()} : std::nullopt; });
                });
            })
            .and_then([&](const std::vector<std::optional<double>>& splits) {
                return std::ranges::none_of(splits, &std::optional<double>::has_value) ? values::adopt(std::move(offset)) : values::each(splits | std::views::join, [&path](double middle) {
                    return values::require(path.InsertKnot(middle, 1), values::Rhino_error::declined);
                }).and_then([&] { return offset_within(surface, std::move(path), heights, stations, tolerance); });
            });
    });
}

auto offset_normal(const ON_Surface& surface, const ON_NurbsCurve& curve, std::span<const rasm_rhino_height> heights, double tolerance)
    -> std::expected<std::unique_ptr<ON_Geometry>, values::Rhino_error> {
    const auto domain = curve.Domain();
    return values::require(!heights.empty() && std::in_range<int>(heights.size()), values::Rhino_error::out_of_range)
        .and_then([&] {
            return values::require(std::ranges::all_of(heights, [](const rasm_rhino_height& height) { return ON_IsValid(height.parameter) && ON_IsValid(height.distance); })
                                       && std::ranges::adjacent_find(heights, std::ranges::greater_equal{}, &rasm_rhino_height::parameter) == heights.end(),
                values::Rhino_error::invalid);
        })
        .and_then([&] { return values::require(curve.Dimension() == 3 && domain.Includes(heights.front().parameter) && domain.Includes(heights.back().parameter), values::Rhino_error::mismatched); })
        .and_then([&] { return values::simple_array_of(heights, [](const rasm_rhino_height& height) { return MakeRadiusSplineData{.m_t = height.parameter, .m_distance = height.distance}; }); })
        .and_then([&](const ON_SimpleArray<MakeRadiusSplineData>& data) {
            const std::unique_ptr<const ON_NurbsCurve> spline{RhinoMakeRadiusSpline(domain, data, curve.IsClosed())};
            ON_NurbsCurve path{curve};
            return values::require(spline != nullptr, values::Rhino_error::declined)
                .and_then([&] { return values::require(spline->Domain() == domain, values::Rhino_error::mismatched); })
                .and_then([&] { return values::require(path.Degree() >= spline->Degree() || path.IncreaseDegree(spline->Degree()), values::Rhino_error::failed); })
                .and_then([&] { return offset_within(surface, std::move(path), *spline, heights, tolerance); });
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
                const auto& [surface, heights, height_count, tolerance] = edit.data.offset;
                return values::build_from([&](const ON_Surface& base, std::span<const rasm_rhino_height> stations, double accuracy) { return offset_normal(base, curve, stations, accuracy); },
                    values::as<ON_Surface>(surface),
                    values::elements_of(heights, height_count),
                    values::positive(tolerance));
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

auto subdivided(std::span<const rasm_rhino_surface_node> nodes) -> std::vector<rasm_rhino_surface_node> {
    return std::views::indices((2U * nodes.size()) - 1U) | std::views::transform([nodes](std::size_t position) {
        const auto& start = nodes[position / 2U];
        const auto& end = nodes[std::min((position / 2U) + 1U, nodes.size() - 1U)];
        return position % 2U == 0U ? start
                                   : rasm_rhino_surface_node{
                                         .uv = {.x = (start.uv.x + end.uv.x) / 2.0, .y = (start.uv.y + end.uv.y) / 2.0}, .parameter = (start.parameter + end.parameter) / 2.0, .fixed = false, .reserved = {}
                                     };
    }) | std::ranges::to<std::vector>();
}

auto solve_level(const ON_Surface& surface, std::span<const rasm_rhino_surface_node> nodes, double tolerance, bool periodic) -> std::expected<std::vector<rasm_rhino_surface_node>, values::Rhino_error> {
    const auto fixed = std::views::indices(static_cast<int>(nodes.size()))
                       | std::views::filter([&](int position) { return nodes[static_cast<std::size_t>(position)].fixed; })
                       | std::ranges::to<std::vector>();
    return values::build_from(
        [&](ON_SimpleArray<ON_2dPoint> points, ON_SimpleArray<int> index, ON_SimpleArray<double> parameters, ON_SimpleArray<double> accuracies) {
            return values::require(RhinoCurveOnSurfaceSolver(surface, points, index, parameters, accuracies, periodic, 1) && points.UnsignedCount() == nodes.size() && parameters.UnsignedCount() == nodes.size(),
                values::Rhino_error::declined)
                .transform([&] {
                    return std::views::zip(std::views::indices(points.Count()), points, parameters) | std::views::transform([&](const auto& solved) {
                        const auto& [position, point, parameter] = solved;
                        return rasm_rhino_surface_node{.uv = {.x = point.x, .y = point.y}, .parameter = parameter, .fixed = std::ranges::binary_search(index, position), .reserved = {}};
                    }) | std::ranges::to<std::vector>();
                });
        },
        values::simple_array_of(nodes, [](const rasm_rhino_surface_node& node) static { return ON_2dPoint{node.uv.x, node.uv.y}; }),
        values::simple_array_of(fixed),
        values::simple_array_of(nodes, &rasm_rhino_surface_node::parameter),
        values::simple_array_of(std::views::single(tolerance)));
}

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
            const auto accuracies = tolerances.empty() ? std::vector<double>(static_cast<std::size_t>(levels)) : tolerances | std::ranges::to<std::vector>();
            return std::ranges::fold_left(std::views::enumerate(accuracies),
                std::expected<std::vector<rasm_rhino_surface_node>, values::Rhino_error>{std::in_place, std::from_range, nodes},
                [&](auto held, const auto& step) {
                    const auto& [level, accuracy] = step;
                    return std::move(held).and_then([&](const std::vector<rasm_rhino_surface_node>& coarse) {
                        return solve_level(surface, level == 0 ? coarse : subdivided(coarse), accuracy, periodic);
                    });
                });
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
