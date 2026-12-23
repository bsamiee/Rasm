#include "rhino/modeling/curves.h"

#include <magic_enum/magic_enum.hpp>
#include <opennurbs_plus.h>
#include <rhinoSdkOverlap.h>

#include <algorithm>
#include <array>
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

#include "rhino/modeling/traversals.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/buffers.h"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.hpp"
#include "rhino/values/identities.h"

namespace rhino::modeling {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr rhino_curve_offset_report initial_offset_report{
    .sampled_deviation = std::numeric_limits<double>::quiet_NaN(), .spine_control_points = 0, .refinements = 0U, .stop = rhino_curve_offset_stop_unavailable, .reserved = 0U
};

// --- [TYPES] ---------------------------------------------------------------------------

struct Offset_step {
    std::unique_ptr<ON_NurbsCurve> curve;
    std::vector<double> splits;
    double max_error;
};

struct Surface_path {
    ON_SimpleArray<ON_2dPoint> uv;
    ON_SimpleArray<double> parameters;
    ON_SimpleArray<int> anchors;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [EDITS]

auto offset_pass(const ON_Surface& surface, const ON_NurbsCurve& path, const ON_NurbsCurve& heights, std::span<const rhino_height> stations, double tolerance, values::Cancellation& cancellation)
    -> std::expected<Offset_step, values::Rhino_error> {
    const auto domain = path.Domain();
    const auto probe_deviation = [&](const ON_NurbsCurve& offset, double parameter) -> std::expected<double, values::Rhino_error> {
        const auto source = path.PointAt(parameter);
        ON_2dPoint foot{ON_2dPoint::NanPoint};
        ON_3dPoint base{ON_3dPoint::NanPoint};
        ON_3dVector normal{ON_3dVector::NanVector};
        return values::require(
            !cancellation.requested() && source.IsValid() && surface.GetClosestPoint(source, &foot.x, &foot.y) && surface.EvNormal(foot.x, foot.y, base, normal), values::Rhino_error::declined)
            .and_then([&] {
                const auto height = heights.PointAt(parameter).x;
                const auto actual = offset.PointAt(parameter);
                return values::require(base.IsValid() && normal.IsUnitVector() && actual.IsValid() && ON_IsValid(height) && source.DistanceTo(base) <= tolerance, values::Rhino_error::declined)
                    .and_then([&] { return values::valid((base + height * normal).DistanceTo(actual)); });
            });
    };
    const auto span_max_deviation = [&](const ON_NurbsCurve& offset, auto probes) -> std::expected<double, values::Rhino_error> {
        double worst{};
        return values::each(probes, [&](double parameter) { return probe_deviation(offset, parameter).transform([&worst](double error) { worst = std::max(worst, error); }); }).transform([&] {
            return worst;
        });
    };

    return values::require(!cancellation.requested(), values::Rhino_error::declined)
        .and_then([&] { return values::simple_array_of(std::views::indices(path.CVCount()), [&](int index) { return std::clamp(path.GrevilleAbcissa(index), domain.Min(), domain.Max()); }); })
        .and_then([&](const ON_SimpleArray<double>& abscissae) {
            return values::require(std::ranges::all_of(abscissae, [](double value) static { return ON_IsValid(value); }), values::Rhino_error::invalid).and_then([&] {
                std::unique_ptr<ON_NurbsCurve> offset{RhinoOffsetCurveNormal(&surface, &path, abscissae, &heights)};
                return values::require(offset && offset->IsValid(), values::Rhino_error::declined).transform([&] { return std::move(offset); });
            });
        })
        .and_then([&](std::unique_ptr<ON_NurbsCurve> offset) {
            const auto knots = path.SpanVector();
            const auto order = path.Order();
            Offset_step step{.curve = std::move(offset), .splits = {}, .max_error = 0.0};
            const auto sample = [&](const auto& ends) {
                const auto& [start, end] = ends;
                const ON_Interval span{start, end};
                const auto first = std::ranges::upper_bound(stations, start, {}, &rhino_height::parameter);
                const auto last = std::ranges::lower_bound(first, stations.end(), end, {}, &rhino_height::parameter);
                const auto grid = std::views::indices(order + 1) | std::views::transform([&](int share) { return span.ParameterAt(static_cast<double>(share) / order); });
                const auto probes = std::views::concat(grid, std::ranges::subrange(first, last) | std::views::transform(&rhino_height::parameter));
                return span_max_deviation(*step.curve, probes).transform([&](double error) {
                    const auto midpoint = span.Mid();
                    step.max_error = std::max(step.max_error, error);
                    step.splits.append_range(error > tolerance && span.Includes(midpoint, true) ? std::optional{midpoint} : std::nullopt);
                });
            };
            return values::require(knots.Count() > 1, values::Rhino_error::failed).and_then([&] { return values::each(knots | std::views::pairwise, sample); }).transform([&] {
                return std::move(step);
            });
        });
}

auto offset_within(const ON_Surface& surface,
    ON_NurbsCurve& path,
    const ON_NurbsCurve& heights,
    std::span<const rhino_height> stations,
    double tolerance,
    const rhino_curve_offset_options& options,
    values::Cancellation& cancellation,
    rhino_curve_offset_report& report) -> std::expected<std::unique_ptr<ON_Geometry>, values::Rhino_error> {
    constexpr auto sdk_limit = static_cast<std::size_t>(std::numeric_limits<int>::max());
    const auto capacity = options.max_control_points == 0U ? sdk_limit : std::min(options.max_control_points, sdk_limit);
    std::unique_ptr<ON_NurbsCurve> best;
    const auto step = [&](std::uint32_t refinements) -> std::expected<std::optional<std::uint32_t>, values::Rhino_error> {
        return offset_pass(surface, path, heights, stations, tolerance, cancellation).and_then([&](Offset_step current) {
            const auto spine_count = path.CVCount();
            const auto improvement = !best || current.max_error < report.sampled_deviation ? std::optional<Offset_step&>{current} : std::nullopt;
            const auto refine = [&] {
                return values::each(current.splits, [&](double middle) {
                    return values::require(!cancellation.requested() && path.InsertKnot(middle, 1), values::Rhino_error::declined);
                }).transform([&] {
                    const auto next = path.CVCount() > spine_count ? std::optional{refinements + 1U} : std::nullopt;
                    report.stop = next ? report.stop : rhino_curve_offset_stop_stalled;
                    return next;
                });
            };
            const std::array conditions{
                std::pair{current.max_error <= tolerance, rhino_curve_offset_stop_converged},
                std::pair{!improvement || current.splits.empty(), rhino_curve_offset_stop_stalled},
                std::pair{refinements == options.max_refinements, rhino_curve_offset_stop_refinement_limit},
                std::pair{static_cast<std::size_t>(spine_count) + current.splits.size() > capacity, rhino_curve_offset_stop_control_point_limit}
            };
            return values::require(!cancellation.requested(), values::Rhino_error::declined).and_then([&] {
                std::ranges::for_each(improvement, [&](Offset_step& closer) {
                    best = std::move(closer.curve);
                    report.sampled_deviation = closer.max_error;
                    report.spine_control_points = spine_count;
                    report.refinements = refinements;
                });
                const auto reason = std::ranges::find(conditions, true, &std::pair<bool, rhino_curve_offset_stop>::first);
                const auto finish = [&] {
                    report.stop = reason->second;
                    return std::expected<std::optional<std::uint32_t>, values::Rhino_error>{std::nullopt};
                };
                return reason == conditions.end() ? refine() : finish();
            });
        });
    };
    return values::require(std::cmp_less_equal(path.CVCount(), capacity), values::Rhino_error::out_of_range)
        .transform_error([&report](values::Rhino_error refusal) {
            report.stop = rhino_curve_offset_stop_control_point_limit;
            return refusal;
        })
        .and_then([&] { return converge(step(0U), step); })
        .and_then([&] { return values::require(!cancellation.requested(), values::Rhino_error::declined); })
        .and_then([&] { return values::adopt(std::move(best)); });
}

auto height_spline(const ON_NurbsCurve& curve, std::span<const rhino_height> heights, values::Cancellation& cancellation) -> std::expected<std::unique_ptr<ON_NurbsCurve>, values::Rhino_error> {
    const auto domain = curve.Domain();
    return values::require(!cancellation.requested(), values::Rhino_error::declined)
        .and_then([&] { return values::require(!heights.empty() && std::in_range<int>(heights.size()), values::Rhino_error::out_of_range); })
        .and_then([&] {
            return values::require(std::ranges::all_of(heights, [](const rhino_height& height) { return ON_IsValid(height.parameter) && ON_IsValid(height.distance); })
                                       && std::ranges::adjacent_find(heights, std::ranges::greater_equal{}, &rhino_height::parameter) == heights.end(),
                values::Rhino_error::invalid);
        })
        .and_then([&] { return values::require(curve.Dimension() == 3 && domain.Includes(heights.front().parameter) && domain.Includes(heights.back().parameter), values::Rhino_error::mismatched); })
        .and_then([&] -> std::expected<std::unique_ptr<ON_NurbsCurve>, values::Rhino_error> {
            const bool linear =
                heights.size() == 1U || (!curve.IsClosed() && heights.size() == 2U && !domain.Includes(heights.front().parameter, true) && !domain.Includes(heights.back().parameter, true));
            const auto ramp = [&] {
                const std::array ends{ON_3dPoint{heights.front().distance, 0.0, 0.0}, ON_3dPoint{heights.back().distance, 0.0, 0.0}};
                auto made = std::make_unique<ON_NurbsCurve>();
                return values::require(made->CreateClampedUniformNurbs(1, static_cast<int>(ends.size()), static_cast<int>(ends.size()), ends.data()) && made->SetDomain(domain.Min(), domain.Max()),
                    values::Rhino_error::failed)
                    .transform([&] { return std::move(made); });
            };
            return linear ? ramp() : values::simple_array_of(heights, [](const rhino_height& height) static {
                return MakeRadiusSplineData{.m_t = height.parameter, .m_distance = height.distance};
            }).and_then([&](ON_SimpleArray<MakeRadiusSplineData> data) -> std::expected<std::unique_ptr<ON_NurbsCurve>, values::Rhino_error> {
                std::unique_ptr<ON_NurbsCurve> spline{RhinoMakeRadiusSpline(domain, std::move(data), curve.IsClosed())};
                return values::require(spline != nullptr, values::Rhino_error::declined).transform([&] { return std::move(spline); });
            });
        });
}

auto offset_normal(const ON_NurbsCurve& curve, const rhino_curve_offset& offset, const rhino_curve_offset_options& options = {}, std::optional<rhino_curve_offset_report&> diagnostic = std::nullopt)
    -> std::expected<std::unique_ptr<ON_Geometry>, values::Rhino_error> {
    values::Cancellation cancellation{options.cancellation};
    auto measured = initial_offset_report;
    auto result = values::build_from(
        [&](const ON_Surface& surface, std::span<const rhino_height> heights, double tolerance) {
            return height_spline(curve, heights, cancellation).and_then([&](const std::unique_ptr<ON_NurbsCurve>& spline) {
                ON_NurbsCurve path{curve};
                return values::require(spline->Domain() == path.Domain(), values::Rhino_error::mismatched)
                    .and_then([&] { return values::require(path.Degree() >= spline->Degree() || path.IncreaseDegree(spline->Degree()), values::Rhino_error::failed); })
                    .and_then([&] {
                        const auto legacy = [&] {
                            auto limits = options;
                            limits.max_refinements = options.max_refinements > 0U ? options.max_refinements : 10U;
                            limits.max_control_points = static_cast<std::size_t>(path.CVCount()) + std::clamp(static_cast<std::size_t>(path.SpanCount()) * 32UZ, 256UZ, 8192UZ);
                            return limits;
                        };
                        return offset_within(surface, path, *spline, heights, tolerance, diagnostic ? options : legacy(), cancellation, measured);
                    });
            });
        },
        values::as<ON_Surface>(offset.surface),
        values::elements_of(offset.heights, offset.height_count),
        values::positive(offset.tolerance));
    measured.stop = !result && cancellation.requested() ? rhino_curve_offset_stop_cancelled : measured.stop;
    std::ranges::for_each(diagnostic, [&](rhino_curve_offset_report& report) { report = measured; });
    return std::move(result).and_then([&](std::unique_ptr<ON_Geometry> displaced) {
        return values::require(diagnostic || measured.stop == rhino_curve_offset_stop_converged, values::Rhino_error::declined).transform([&] { return std::move(displaced); });
    });
}

auto reflection_planes(const ON_NurbsCurve& curve, double tolerance, double angle) -> std::expected<ON_SimpleArray<ON_Plane>, values::Rhino_error> {
    ON_SimpleArray<ON_PlaneEquation> equations;
    const int found = ON_Symmetry::FindNurbsCurveReflectionSymmetries(curve, tolerance, angle, equations);
    return values::require(found == equations.Count(), values::Rhino_error::failed).and_then([&] {
        return values::simple_array_of(equations, [](const ON_PlaneEquation& equation) static { return ON_Plane{equation}; });
    });
}

auto perform_edit(const ON_NurbsCurve& curve, const rhino_curve_edit& edit) -> std::expected<std::unique_ptr<ON_Geometry>, values::Rhino_error> {
    return values::visit_enumerator(edit.kind,
        values::Overloaded{
            [&](magic_enum::enum_constant<rhino_curve_edit_kind_offset_normal>) { return offset_normal(curve, edit.data.offset); },
            [&](magic_enum::enum_constant<rhino_curve_edit_kind_symmetrize>) {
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

extern "C" rhino_status rhino_curve_edit_apply(const void* curve, const rhino_curve_edit* edit, void* _Nullable* _Nonnull result) noexcept {
    return values::boundary(
        values::borrowed(result),
        [curve](const rhino_curve_edit& stated) { return values::as<ON_NurbsCurve>(curve).and_then([&stated](const ON_NurbsCurve& source) { return perform_edit(source, stated); }); },
        values::borrowed(edit));
}

extern "C" rhino_status rhino_curve_offset_normal(
    const void* curve, const rhino_curve_offset* offset, uint32_t max_refinements, rhino_cancellation cancellation, void* _Nullable* _Nonnull result) noexcept {
    return values::boundary(
        values::borrowed(result),
        [=](const rhino_curve_offset& stated) {
            return values::as<ON_NurbsCurve>(curve).and_then([&](const ON_NurbsCurve& source) {
                return offset_normal(source, stated, {.max_control_points = 0U, .max_refinements = max_refinements, .reserved = 0U, .cancellation = cancellation});
            });
        },
        values::borrowed(offset));
}

extern "C" rhino_status rhino_curve_offset_normal_solve(
    const void* curve, const rhino_curve_offset* offset, const rhino_curve_offset_options* options, rhino_curve_offset_report* report, void* _Nullable* _Nonnull result) noexcept {
    const auto diagnosis = values::borrowed(report);
    std::ranges::for_each(diagnosis, [](rhino_curve_offset_report& out) static { out = initial_offset_report; });
    return values::boundary(
        values::borrowed(result),
        [curve](const rhino_curve_offset& stated, const rhino_curve_offset_options& limits, rhino_curve_offset_report& measured) {
            return values::as<ON_NurbsCurve>(curve).and_then([&](const ON_NurbsCurve& source) { return offset_normal(source, stated, limits, measured); });
        },
        values::borrowed(offset),
        values::borrowed(options),
        diagnosis);
}

extern "C" rhino_status rhino_curve_symmetry_read(const void* curve, double tolerance, double angle_tolerance, rhino_rows planes) noexcept {
    return values::boundary(
        [=](const rhino_rows& receiver) {
            return values::build_from(
                [&](const ON_NurbsCurve& source, double accuracy, double angle) {
                    return reflection_planes(source, accuracy, angle).transform([&](const ON_SimpleArray<ON_Plane>& mirrors) { values::deliver(receiver, mirrors); });
                },
                values::as<ON_NurbsCurve>(curve),
                values::positive(tolerance),
                values::positive(angle_tolerance));
        },
        values::receiver_of(planes));
}

// --- [OVERLAPS]

namespace {

auto overlaps(const ON_SimpleArray<const ON_Geometry*>& geometries, const rhino_overlap& options, const auto& receiver) -> std::expected<void, values::Rhino_error> {
    const ON_SimpleArray<const ON_Geometry*> unlocked;
    const auto locked = values::borrowed(static_cast<const ON_SimpleArray<const ON_Geometry*>*>(options.locked));
    values::Cancellation cancellation{options.cancellation};
    return values::build_from(
        [&](const ON_Plane& plane, double tolerance, RhinoOverlapMode mode) {
            const auto stop = cancellation.terminator();
            ON_ClassArray<CRhinoOverlapFate> fates;
            return values::require(!cancellation.requested(), values::Rhino_error::declined).and_then([&] {
                const bool found = RhinoGetOverlaps(geometries, plane, tolerance, mode, locked ? *locked : unlocked, options.locked_alone, fates, stop ? &*stop : nullptr);
                auto affected = fates | std::views::take(found ? fates.Count() : 0);
                const auto retain = [](const CRhinoOverlapFate& fate) static {
                    const auto replacement = values::borrowed(fate.Replacement());
                    std::unique_ptr<ON_Geometry> owned{replacement ? replacement->DuplicateCurve() : nullptr};
                    return values::require(!replacement || owned != nullptr, values::Rhino_error::out_of_memory).transform([&] { return std::move(owned); });
                };
                return values::require(!cancellation.requested(), values::Rhino_error::declined)
                    .and_then([&] { return values::traverse(affected, retain); })
                    .and_then([&](std::vector<std::unique_ptr<ON_Geometry>> held) {
                        std::vector<rhino_component_index> segments;
                        segments.reserve(
                            std::ranges::fold_left(affected, std::size_t{}, [](std::size_t count, const CRhinoOverlapFate& fate) static { return count + fate.m_dead_segments.UnsignedCount(); }));
                        std::vector<rhino_overlap_fate> rows;
                        rows.reserve(held.size());
                        std::ranges::for_each(std::views::zip(affected, held), [&](const auto& entry) {
                            const auto& [fate, replacement] = entry;
                            const auto first = segments.size();
                            segments.append_range(fate.m_dead_segments | std::views::transform([](const ON_COMPONENT_INDEX& index) static { return std::bit_cast<rhino_component_index>(index); }));
                            rows.push_back(
                                {.segments = first == segments.size() ? nullptr : std::span{segments}.subspan(first).data(),
                                    .segment_count = segments.size() - first,
                                    .replacement = replacement.get(),
                                    .object = fate.m_object_index,
                                    .entire = fate.m_entire,
                                    .reserved = {}});
                        });
                        return values::require(!cancellation.requested(), values::Rhino_error::declined).and_then([&] { return values::deliver_owned(receiver, rows, std::span{held}); });
                    });
            });
        },
        values::plane_of(options.plane),
        values::positive(options.tolerance),
        values::enumerator_of(options.mode).transform([](rhino_overlap_mode mode) static { return static_cast<RhinoOverlapMode>(mode); }));
}

auto read_overlaps(std::optional<const ON_SimpleArray<const ON_Geometry*>&> geometries, std::optional<const rhino_overlap&> options, const auto& receiver) noexcept -> rhino_status {
    return values::boundary(
        [](const auto& inputs, const rhino_overlap& request, const auto& out) static { return overlaps(inputs, request, out); }, geometries, options, values::receiver_of(receiver));
}

}

extern "C" rhino_status rhino_overlaps_read(const void* geometries, const rhino_overlap* options, rhino_rows fates) noexcept {
    return read_overlaps(values::borrowed(static_cast<const ON_SimpleArray<const ON_Geometry*>*>(geometries)), values::borrowed(options), fates);
}

extern "C" rhino_status rhino_overlaps_read_owned(const void* geometries, const rhino_overlap* options, rhino_owned_rows fates) noexcept {
    return read_overlaps(values::borrowed(static_cast<const ON_SimpleArray<const ON_Geometry*>*>(geometries)), values::borrowed(options), fates);
}

// --- [HIDDEN_LINES]

extern "C" int32_t rhino_hidden_line_perspective_clip_count() noexcept { return ON_HiddenLineDrawing::PerspectiveViewClipCount; }

// --- [DIFFERENTIALS]

namespace {

auto differentials_of(std::span<const rhino_vector> input) -> std::expected<rhino_curve_differentials, values::Rhino_error> {
    std::array<ON_3dVector, 4> derivatives{};
    return values::require(input.size() <= derivatives.size(), values::Rhino_error::out_of_range).transform([&] {
        std::ranges::transform(input, derivatives.begin(), [](const rhino_vector& vector) static { return std::bit_cast<ON_3dVector>(vector); });
        const auto& [d1, d2, d3, d4] = derivatives;
        const auto available = std::span{derivatives}.first(input.size());
        const auto valid = d1.IsZero() ? 0UZ : static_cast<std::size_t>(std::ranges::find_if_not(available, &ON_3dVector::IsValid) - available.begin());
        ON_3dVector tangent{};
        ON_3dVector curvature{};
        ON_3dVector jerk{};
        ON_3dVector yank{};
        const auto evaluated = [&](bool condition, std::size_t count) { return condition && tangent.IsUnitVector() ? std::optional{count} : std::nullopt; };
        const auto order = evaluated(valid >= 4U && ON_EvYank(d1, d2, d3, d4, tangent, curvature, jerk, yank) && curvature.IsValid() && jerk.IsValid() && yank.IsValid(), 4U)
                               .or_else([&] { return evaluated(valid >= 3U && ON_EvJerk(d1, d2, d3, tangent, curvature, jerk) && curvature.IsValid() && jerk.IsValid(), 3U); })
                               .or_else([&] { return evaluated(valid >= 2U && ON_EvCurvature(d1, d2, tangent, curvature) && curvature.IsValid(), 2U); })
                               .or_else([&] { return evaluated(valid >= 1U && ON_EvTangent(d1, ON_3dVector::ZeroVector, tangent), 1U); })
                               .value_or(0U);
        ON_3dVector torsion_tangent{};
        ON_3dVector torsion_curvature{};
        double torsion{};
        const bool has_torsion = valid >= 3U && ON_EvCurvature1Der(d1, d2, d3, torsion_tangent, torsion_curvature, nullptr, &torsion) && ON_IsValid(torsion);
        rhino_curve_differentials result{};
        result.torsion = has_torsion ? torsion : 0.0;
        result.defined = has_torsion ? rhino_curve_differential_flags_torsion : rhino_curve_differential_flags_none;
        const std::array vectors{tangent, curvature, jerk, yank};
        const std::array members{&rhino_curve_differentials::tangent, &rhino_curve_differentials::curvature, &rhino_curve_differentials::jerk, &rhino_curve_differentials::yank};
        constexpr std::array flags{rhino_curve_differential_flags_tangent, rhino_curve_differential_flags_curvature, rhino_curve_differential_flags_jerk, rhino_curve_differential_flags_yank};
        std::ranges::for_each(std::views::zip(vectors, members, flags) | std::views::take(static_cast<std::ptrdiff_t>(order)), [&](const auto& row) {
            const auto& [vector, destination, flag] = row;
            result.*destination = std::bit_cast<rhino_vector>(vector);
            result.defined = static_cast<rhino_curve_differential_flags>(std::to_underlying(result.defined) | std::to_underlying(flag));
        });
        return result;
    });
}

}

extern "C" rhino_status rhino_curve_differentials_read(const rhino_vector* _Nullable derivatives, size_t count, rhino_curve_differentials* result) noexcept {
    return values::boundary(values::borrowed(result), [=] { return values::elements_of(derivatives, count).and_then(differentials_of); });
}

// --- [SURFACE_CURVES]

namespace {

auto solve(const ON_Surface& surface, std::span<const rhino_surface_node> nodes, ON_SimpleArray<double> tolerances, const rhino_surface_curve_options& options)
    -> std::expected<Surface_path, values::Rhino_error> {
    return values::require(nodes.size() >= 2U && nodes.front().fixed && nodes.back().fixed
                               && std::ranges::all_of(nodes, [](const rhino_surface_node& node) static { return ON_IsValid(node.uv.x) && ON_IsValid(node.uv.y) && ON_IsValid(node.parameter); })
                               && std::ranges::all_of(tolerances, [](double tolerance) static { return ON_IsValid(tolerance); })
                               && std::ranges::adjacent_find(nodes, std::ranges::greater_equal{}, &rhino_surface_node::parameter) == nodes.end(),
        values::Rhino_error::invalid)
        .and_then([&] { return values::product_of(std::array{nodes.size() - 1UZ, 1UZ << (tolerances.UnsignedCount() - 1U)}); })
        .and_then([&](std::size_t segments) {
            const auto sdk_limit = static_cast<std::size_t>(std::numeric_limits<int>::max());
            const auto max_samples = options.max_samples == 0U ? sdk_limit : std::min(sdk_limit, options.max_samples);
            return values::require(segments < max_samples, values::Rhino_error::out_of_range).transform([segments] { return segments + 1U; });
        })
        .and_then([&](std::size_t count) {
            Surface_path path;
            auto& [points, parameters, indices] = path;
            return values::require(points.Reserve(count) && parameters.Reserve(count) && indices.Reserve(nodes.size()), values::Rhino_error::out_of_memory)
                .and_then([&] {
                    std::ranges::for_each(nodes, [&](const rhino_surface_node& node) {
                        points.Append(ON_2dPoint{node.uv.x, node.uv.y});
                        parameters.Append(node.parameter);
                    });
                    const auto fixed_at = [nodes](std::size_t index) { return nodes[index].fixed; };
                    std::ranges::for_each(std::views::indices(nodes.size()) | std::views::filter(fixed_at), [&](std::size_t index) { indices.Append(static_cast<int>(index)); });
                    const int fixed = indices.Count();
                    return values::require(RhinoCurveOnSurfaceSolver(surface, points, indices, parameters, tolerances, options.periodic, options.levels), values::Rhino_error::declined).and_then([&] {
                        return values::require(points.UnsignedCount() == count && parameters.UnsignedCount() == count && indices.Count() == fixed && indices[0] == 0
                                                   && *indices.Last() == points.Count() - 1 && std::ranges::adjacent_find(indices, std::ranges::greater_equal{}) == indices.end()
                                                   && std::ranges::adjacent_find(parameters, std::ranges::greater_equal{}) == parameters.end()
                                                   && std::ranges::all_of(parameters, [](double parameter) static { return ON_IsValid(parameter); })
                                                   && std::ranges::all_of(points, &ON_2dPoint::IsValid),
                            values::Rhino_error::failed);
                    });
                })
                .transform([&] { return std::move(path); });
        });
}

auto solve_path(const ON_Surface& surface,
    std::span<const rhino_surface_node> input,
    const rhino_surface_curve_options& options,
    std::optional<const rhino_rows&> solved,
    std::optional<const rhino_rows&> anchors,
    std::optional<void*&> curve) -> std::expected<void, values::Rhino_error> {
    const auto tolerances = [&] {
        return values::require(options.levels >= 1 && options.levels < std::numeric_limits<int>::digits, values::Rhino_error::out_of_range).and_then([&] {
            const auto specified = values::borrowed(options.tolerances);
            return specified
                       ? values::elements_of(options.tolerances, static_cast<std::size_t>(options.levels)).and_then([](std::span<const double> rows) static { return values::simple_array_of(rows); })
                       : values::simple_array_of(std::views::repeat(0.0, options.levels));
        });
    };
    const auto deliver_path = [&](const Surface_path& path) {
        const auto nodes = [&] {
            const auto node = [](ON_2dPoint uv, double parameter) static { return rhino_surface_node{.uv = {.x = uv.x, .y = uv.y}, .parameter = parameter, .fixed = false, .reserved = {}}; };
            auto rows = std::views::zip_transform(node, path.uv, path.parameters) | std::ranges::to<std::vector>();
            std::ranges::for_each(path.anchors, [&rows](int position) { rows[static_cast<std::size_t>(position)].fixed = true; });
            return rows;
        };
        const auto fixed = [&] {
            auto slots = std::views::indices(input.size()) | std::views::filter([input](std::size_t at) { return input[at].fixed; });
            const auto row = [](std::size_t at, int sample) static { return rhino_surface_anchor{.input_index = static_cast<int>(at), .sample_index = sample}; };
            return std::views::zip_transform(row, std::move(slots), std::span{path.anchors}) | std::ranges::to<std::vector>();
        };
        const auto results = solved ? std::optional{nodes()} : std::nullopt;
        const auto correspondence = anchors ? std::optional{fixed()} : std::nullopt;
        std::ranges::for_each(results, [&](const auto& rows) { values::deliver(*solved, rows); });
        std::ranges::for_each(correspondence, [&](const auto& rows) { values::deliver(*anchors, rows); });
    };
    return values::require(!curve || ON_IsValidPositiveNumber(options.fitting_tolerance), values::Rhino_error::invalid)
        .and_then(tolerances)
        .and_then([&](ON_SimpleArray<double> accuracies) { return solve(surface, input, std::move(accuracies), options); })
        .and_then([&](const Surface_path& path) {
            return values::decode_optional(curve, [&](void*&) {
                return values::adopt(std::unique_ptr<ON_NurbsCurve>{RhinoFitPointsOnSurface(surface, path.uv, options.fitting_tolerance, options.periodic)});
            }).transform([&](std::optional<std::unique_ptr<ON_Geometry>> fitted) {
                deliver_path(path);
                std::ranges::for_each(fitted, [&](std::unique_ptr<ON_Geometry>& geometry) { *curve = geometry.release(); });
            });
        });
}

}

extern "C" rhino_status rhino_surface_curve_solve(
    const void* surface, const rhino_surface_node* nodes, size_t count, const double* _Nullable tolerances, int32_t levels, bool periodic, rhino_rows solved) noexcept {
    const rhino_surface_curve_options options{.tolerances = tolerances, .max_samples = 0U, .fitting_tolerance = 0.0, .levels = levels, .periodic = periodic, .reserved = {}};
    return values::receiver_of(solved) ? rhino_surface_curve_solve_with_anchors(surface, nodes, count, &options, &solved, nullptr, nullptr) : rhino_status_invalid;
}

extern "C" rhino_status rhino_surface_curve_solve_with_anchors(const void* surface,
    const rhino_surface_node* nodes,
    size_t count,
    const rhino_surface_curve_options* options,
    const rhino_rows* _Nullable solved,
    const rhino_rows* _Nullable anchors,
    void* _Nullable* _Nullable curve) noexcept {
    const auto fitted = values::borrowed(curve);
    std::ranges::for_each(fitted, [](void*& out) static { out = nullptr; });
    const auto samples = values::borrowed(solved).and_then(values::receiver_of<rhino_rows>);
    const auto correspondence = values::borrowed(anchors).and_then(values::receiver_of<rhino_rows>);
    return values::boundary(
        [=](const rhino_surface_curve_options& request) {
            return values::build_from([&](const ON_Surface& base, std::span<const rhino_surface_node> rough) { return solve_path(base, rough, request, samples, correspondence, fitted); },
                values::as<ON_Surface>(surface),
                values::elements_of(nodes, count));
        },
        values::borrowed(options));
}

}
