#include "curves.h"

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

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/traversal.hpp"
#include "results.hpp"
#include "rhino/arguments.hpp"
#include "rhino/boundary.hpp"
#include "rhino/buffers.h"
#include "rhino/enumerations.hpp"
#include "rhino/errors.h"
#include "rhino/errors.hpp"
#include "rhino/geometry.hpp"
#include "rhino/identities.h"

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::iterate;
using data::outcomes::traverse;

namespace rhino::modeling {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto sdk_count_limit = static_cast<std::size_t>(std::numeric_limits<int>::max());

// --- [TYPES] ---------------------------------------------------------------------------

static_assert(rhino_hidden_line_perspective_clip_count == ON_HiddenLineDrawing::PerspectiveViewClipCount);

struct Offset_pass {
    std::unique_ptr<ON_NurbsCurve> curve;
    std::vector<double> splits{};
    double deviation{};
};

struct Surface_path {
    ON_SimpleArray<ON_2dPoint> uv{};
    ON_SimpleArray<double> parameters{};
    ON_SimpleArray<int> anchors{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OFFSETS]

auto height_spline(const ON_NurbsCurve& curve, std::span<const rhino_height> heights) -> std::expected<std::unique_ptr<ON_NurbsCurve>, values::Rhino_error> {
    const auto domain = curve.Domain();
    const auto ramp = [&] {
        const std::array ends{ON_3dPoint{heights.front().distance, 0.0, 0.0}, ON_3dPoint{heights.back().distance, 0.0, 0.0}};
        constexpr auto count = static_cast<int>(ends.size());
        auto made = std::make_unique<ON_NurbsCurve>();
        return values::require(made->CreateClampedUniformNurbs(1, count, count, ends.data()) && made->SetDomain(domain.Min(), domain.Max()), values::Rhino_error::failed).transform([&] {
            return std::move(made);
        });
    };
    const auto interpolate = [&] {
        return values::simple_array_of(heights, [](const rhino_height& height) static {
            return MakeRadiusSplineData{.m_t = height.parameter, .m_distance = height.distance};
        }).and_then([&](ON_SimpleArray<MakeRadiusSplineData> data) {
            std::unique_ptr<ON_NurbsCurve> spline{RhinoMakeRadiusSpline(domain, std::move(data), curve.IsClosed())};
            return values::require(spline != nullptr, values::Rhino_error::declined).transform([&] { return std::move(spline); });
        });
    };
    return values::require(!heights.empty() && std::in_range<int>(heights.size()), values::Rhino_error::out_of_range)
        .and_then([&] {
            return values::require(std::ranges::all_of(heights, [](const rhino_height& height) static { return ON_IsValid(height.parameter) && ON_IsValid(height.distance); })
                                       && std::ranges::adjacent_find(heights, std::ranges::greater_equal{}, &rhino_height::parameter) == heights.end(),
                values::Rhino_error::invalid);
        })
        .and_then([&] { return values::require(curve.Dimension() == 3 && domain.Includes(heights.front().parameter) && domain.Includes(heights.back().parameter), values::Rhino_error::mismatched); })
        .and_then([&] {
            const bool spans_ends = heights.size() == 2U && !domain.Includes(heights.front().parameter, true) && !domain.Includes(heights.back().parameter, true);
            return heights.size() == 1U || (spans_ends && !curve.IsClosed()) ? ramp() : interpolate();
        });
}

auto offset_pass(const ON_Surface& surface, const ON_NurbsCurve& path, const ON_NurbsCurve& spline, std::span<const rhino_height> heights, double tolerance, values::Cancellation& cancellation)
    -> std::expected<Offset_pass, values::Rhino_error> {
    const auto domain = path.Domain();
    const auto deviation_at = [&](const ON_NurbsCurve& offset, double parameter) {
        const auto source = path.PointAt(parameter);
        ON_2dPoint foot{ON_2dPoint::NanPoint};
        ON_3dPoint base{ON_3dPoint::NanPoint};
        ON_3dVector normal{ON_3dVector::NanVector};
        return values::require(!cancellation.requested() && source.IsValid() && surface.GetClosestPoint(source, &foot.x, &foot.y) && surface.EvNormal(foot.x, foot.y, base, normal)
                                   && normal.IsUnitVector() && source.DistanceTo(base) <= tolerance,
            values::Rhino_error::declined)
            .and_then([&] {
                const auto deviation = (base + spline.PointAt(parameter).x * normal).DistanceTo(offset.PointAt(parameter));
                return values::require(ON_IsValid(deviation), values::Rhino_error::declined).transform([deviation] { return deviation; });
            });
    };
    const auto measure = [&](Offset_pass pass) {
        const auto knots = path.SpanVector();
        const auto order = path.Order();
        const auto measure_span = [&](const auto& ends) {
            const auto& [start, end] = ends;
            const ON_Interval span{start, end};
            const auto first = std::ranges::upper_bound(heights, start, {}, &rhino_height::parameter);
            const auto last = std::ranges::lower_bound(first, heights.end(), end, {}, &rhino_height::parameter);
            const auto grid = std::views::indices(order + 1) | std::views::transform([&](int share) { return span.ParameterAt(static_cast<double>(share) / order); });
            double worst{};
            const auto probe = [&](double parameter) { return deviation_at(*pass.curve, parameter).transform([&worst](double deviation) { worst = std::max(worst, deviation); }); };
            return each(std::views::concat(grid, std::ranges::subrange(first, last) | std::views::transform(&rhino_height::parameter)), probe).transform([&] {
                const auto middle = span.Mid();
                pass.deviation = std::max(pass.deviation, worst);
                pass.splits.append_range(worst > tolerance && span.Includes(middle, true) ? std::optional{middle} : std::nullopt);
            });
        };
        return values::require(knots.Count() > 1, values::Rhino_error::failed).and_then([&] { return each(knots | std::views::pairwise, measure_span); }).transform([&pass] {
            return std::move(pass);
        });
    };
    return values::require(!cancellation.requested(), values::Rhino_error::declined)
        .and_then([&] { return values::simple_array_of(std::views::indices(path.CVCount()), [&](int index) { return std::clamp(path.GrevilleAbcissa(index), domain.Min(), domain.Max()); }); })
        .and_then([&](const ON_SimpleArray<double>& abscissae) {
            std::unique_ptr<ON_NurbsCurve> offset{RhinoOffsetCurveNormal(&surface, &path, abscissae, &spline)};
            return values::require(offset && offset->IsValid(), values::Rhino_error::declined).transform([&] { return Offset_pass{.curve = std::move(offset)}; });
        })
        .and_then(measure);
}

auto offset_within(const ON_Surface& surface,
    ON_NurbsCurve& path,
    const ON_NurbsCurve& spline,
    std::span<const rhino_height> heights,
    double tolerance,
    const rhino_curve_offset& limits,
    values::Cancellation& cancellation,
    rhino_curve_offset_report& report) -> std::expected<std::unique_ptr<ON_Geometry>, values::Rhino_error> {
    const auto capacity = limits.max_control_points == 0U ? sdk_count_limit : std::min(limits.max_control_points, sdk_count_limit);
    std::unique_ptr<ON_NurbsCurve> nearest;
    const auto refine = [&](std::span<const double> splits, std::uint32_t refinements) {
        const auto count = path.CVCount();
        return each(splits, [&](double middle) { return values::require(path.InsertKnot(middle, 1), values::Rhino_error::declined); }).transform([&] {
            const bool grew = path.CVCount() > count;
            report.stop = grew ? report.stop : rhino_curve_offset_stop_stalled;
            return grew ? std::optional{refinements + 1U} : std::nullopt;
        });
    };
    const auto step = [&](std::uint32_t refinements) -> std::expected<std::optional<std::uint32_t>, values::Rhino_error> {
        return offset_pass(surface, path, spline, heights, tolerance, cancellation).and_then([&](Offset_pass pass) {
            const auto closer = !nearest || pass.deviation < report.sampled_deviation ? std::optional<Offset_pass&>{pass} : std::nullopt;
            std::ranges::for_each(closer, [&](Offset_pass& nearer) {
                nearest = std::move(nearer.curve);
                report = {.sampled_deviation = nearer.deviation, .spine_control_points = path.CVCount(), .refinements = refinements, .stop = report.stop, .reserved = 0U};
            });
            const auto stop = pass.deviation <= tolerance                                                ? std::optional{rhino_curve_offset_stop_converged}
                              : !closer || pass.splits.empty()                                           ? std::optional{rhino_curve_offset_stop_stalled}
                              : refinements == limits.max_refinements                                    ? std::optional{rhino_curve_offset_stop_refinement_limit}
                              : static_cast<std::size_t>(path.CVCount()) + pass.splits.size() > capacity ? std::optional{rhino_curve_offset_stop_control_point_limit}
                                                                                                         : std::nullopt;
            report.stop = stop.value_or(report.stop);
            return stop ? std::expected<std::optional<std::uint32_t>, values::Rhino_error>{std::nullopt} : refine(pass.splits, refinements);
        });
    };
    const bool fits = std::cmp_less_equal(path.CVCount(), capacity);
    report.stop = fits ? report.stop : rhino_curve_offset_stop_control_point_limit;
    return values::require(fits, values::Rhino_error::out_of_range).and_then([&] { return iterate(0U, step); }).and_then([&](std::uint32_t) { return values::adopt(std::move(nearest)); });
}

auto offset_normal(const ON_NurbsCurve& curve, const rhino_curve_offset& offset, rhino_curve_offset_report& report) -> std::expected<std::unique_ptr<ON_Geometry>, values::Rhino_error> {
    values::Cancellation cancellation{offset.cancellation};
    auto made = values::build_from(
        [&](const ON_Surface& surface, std::span<const rhino_height> heights, double tolerance) {
            return height_spline(curve, heights).and_then([&](const std::unique_ptr<ON_NurbsCurve>& spline) {
                ON_NurbsCurve path{curve};
                return values::require(spline->Domain() == path.Domain(), values::Rhino_error::mismatched)
                    .and_then([&] { return values::require(path.Degree() >= spline->Degree() || path.IncreaseDegree(spline->Degree()), values::Rhino_error::failed); })
                    .and_then([&] { return offset_within(surface, path, *spline, heights, tolerance, offset, cancellation, report); });
            });
        },
        values::as<ON_Surface>(offset.surface),
        values::elements_of(offset.heights, offset.height_count),
        values::positive(offset.tolerance));
    const bool stopped = cancellation.requested();
    report.stop = stopped ? rhino_curve_offset_stop_cancelled : report.stop;
    return values::require(!stopped, values::Rhino_error::declined).and_then([&] { return std::move(made); });
}

}

extern "C" rhino_status rhino_curve_offset_normal(const void* curve, const rhino_curve_offset* offset, rhino_curve_offset_report* report, void* _Nullable* _Nonnull result) noexcept {
    const auto measured = borrowed(report);
    std::ranges::for_each(measured, [](rhino_curve_offset_report& out) static noexcept {
        out = {.sampled_deviation = std::numeric_limits<double>::quiet_NaN(), .spine_control_points = 0, .refinements = 0U, .stop = rhino_curve_offset_stop_unavailable, .reserved = 0U};
    });
    return values::boundary(
        borrowed(result),
        [curve](const rhino_curve_offset& stated, rhino_curve_offset_report& out) {
            return values::as<ON_NurbsCurve>(curve).and_then([&](const ON_NurbsCurve& source) { return offset_normal(source, stated, out); });
        },
        borrowed(offset),
        measured);
}

// --- [SYMMETRY]

namespace {

auto symmetrize(const ON_NurbsCurve& curve, const rhino_curve_symmetry& symmetry) -> std::expected<std::unique_ptr<ON_Geometry>, values::Rhino_error> {
    const auto radius = ON_IsValid(symmetry.radius) ? symmetry.radius : ON_DBL_QNAN;
    return values::build_from(
        [&](const ON_Plane& plane, double tolerance) {
            return values::modify(std::unique_ptr<ON_NurbsCurve>{ON_NurbsCurve::New(curve)}, [&](ON_NurbsCurve& made) {
                return symmetry.rotate ? ON_Symmetry::MakeNurbsCurveRotationSymmetric(plane, radius, tolerance, made)
                                       : ON_Symmetry::MakeNurbsCurveReflectionSymmetric(plane.plane_equation, tolerance, made);
            });
        },
        values::plane_of(symmetry.plane),
        values::positive(symmetry.tolerance));
}

auto reflection_planes(const ON_NurbsCurve& curve, double tolerance, double angle) -> std::expected<ON_SimpleArray<ON_Plane>, values::Rhino_error> {
    ON_SimpleArray<ON_PlaneEquation> equations;
    ON_Symmetry::FindNurbsCurveReflectionSymmetries(curve, tolerance, angle, equations);
    return values::simple_array_of(equations, [](const ON_PlaneEquation& equation) static { return ON_Plane{equation}; });
}

}

extern "C" rhino_status rhino_curve_symmetrize(const void* curve, const rhino_curve_symmetry* symmetry, void* _Nullable* _Nonnull result) noexcept {
    return values::boundary(
        borrowed(result),
        [curve](const rhino_curve_symmetry& stated) { return values::as<ON_NurbsCurve>(curve).and_then([&stated](const ON_NurbsCurve& source) { return symmetrize(source, stated); }); },
        borrowed(symmetry));
}

extern "C" rhino_status rhino_curve_symmetries_read(const void* curve, double tolerance, double angle_tolerance, rhino_rows planes) noexcept {
    return values::boundary(
        [=](const rhino_rows& receiver) {
            return values::build_from(reflection_planes, values::as<ON_NurbsCurve>(curve), values::positive(tolerance), values::positive(angle_tolerance))
                .transform([&receiver](const ON_SimpleArray<ON_Plane>& mirrors) { values::deliver(receiver, mirrors); });
        },
        values::receiver_of(planes));
}

// --- [OVERLAPS]

namespace {

auto deliver_fates(const ON_ClassArray<CRhinoOverlapFate>& fates, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    const auto replace = [](const CRhinoOverlapFate& fate) static {
        const auto replacement = borrowed(fate.Replacement());
        std::unique_ptr<ON_Geometry> owned{replacement ? replacement->DuplicateCurve() : nullptr};
        return values::require(!replacement || owned != nullptr, values::Rhino_error::out_of_memory).transform([&] { return std::move(owned); });
    };
    return traverse(fates, replace).and_then([&](std::vector<std::unique_ptr<ON_Geometry>> replacements) {
        const auto segments = fates
                              | std::views::transform([](const CRhinoOverlapFate& fate) static -> const auto& { return fate.m_dead_segments; })
                              | std::views::join
                              | std::views::transform([](const ON_COMPONENT_INDEX& index) static { return std::bit_cast<rhino_component_index>(index); })
                              | std::ranges::to<std::vector>();
        std::vector<rhino_overlap_fate> rows;
        rows.reserve(replacements.size());
        std::span rest{segments};
        std::ranges::for_each(fates, [&](const CRhinoOverlapFate& fate) {
            const auto count = fate.m_dead_segments.UnsignedCount();
            rows.push_back({.segments = count == 0U ? nullptr : rest.data(), .segment_count = count, .object = fate.m_object_index, .entire = fate.m_entire, .reserved = {}});
            rest = rest.subspan(count);
        });
        return values::deliver(receiver, rows, std::span{replacements});
    });
}

auto overlaps(const ON_SimpleArray<const ON_Geometry*>& pieces, const rhino_overlap& options, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    values::Cancellation cancellation{options.cancellation};
    const auto active = [&cancellation] { return values::require(!cancellation.requested(), values::Rhino_error::declined); };
    return values::build_from(
        [&](const ON_SimpleArray<const ON_Geometry*>& locked, const ON_Plane& plane, double tolerance, rhino_overlap_mode mode) {
            ON_ClassArray<CRhinoOverlapFate> fates;
            return active()
                .transform([&] {
                    const auto stop = cancellation.terminator();
                    RhinoGetOverlaps(pieces, plane, tolerance, static_cast<RhinoOverlapMode>(mode), locked, options.locked_alone, fates, stop ? &*stop : nullptr);
                })
                .and_then(active)
                .and_then([&] { return deliver_fates(fates, receiver); });
        },
        pieces_of<ON_Geometry>(options.locked, options.locked_count),
        values::plane_of(options.plane),
        values::positive(options.tolerance),
        values::enumerator_of(options.mode));
}

}

extern "C" rhino_status rhino_overlaps_read(const void* _Nonnull const* _Nullable geometries, size_t count, const rhino_overlap* options, rhino_rows fates) noexcept {
    return values::boundary(
        [geometries, count](const rhino_overlap& stated, const rhino_rows& receiver) {
            return pieces_of<ON_Geometry>(geometries, count).and_then([&](const ON_SimpleArray<const ON_Geometry*>& pieces) { return overlaps(pieces, stated, receiver); });
        },
        borrowed(options),
        values::receiver_of(fates));
}

// --- [SURFACE_CURVES]

namespace {

auto level_tolerances(const rhino_surface_curve_options& options) -> std::expected<ON_SimpleArray<double>, values::Rhino_error> {
    const auto stated = [&options] {
        return values::elements_of(options.tolerances, static_cast<std::size_t>(options.levels)).and_then([](std::span<const double> rows) static {
            return values::require(std::ranges::all_of(rows, [](double tolerance) static { return ON_IsValid(tolerance); }), values::Rhino_error::invalid).and_then([rows] {
                return values::simple_array_of(rows);
            });
        });
    };
    return values::require(options.levels >= 1 && options.levels < std::numeric_limits<int>::digits, values::Rhino_error::out_of_range).and_then([&] {
        return options.tolerances == nullptr ? values::simple_array_of(std::views::repeat(0.0, options.levels)) : stated();
    });
}

auto solve(const ON_Surface& surface, std::span<const rhino_surface_node> nodes, ON_SimpleArray<double> tolerances, const rhino_surface_curve_options& options)
    -> std::expected<Surface_path, values::Rhino_error> {
    const auto usable = [](const rhino_surface_node& node) static { return ON_IsValid(node.uv.x) && ON_IsValid(node.uv.y) && ON_IsValid(node.parameter); };
    const auto capacity = options.max_samples == 0U ? sdk_count_limit : std::min(sdk_count_limit, options.max_samples);
    return values::require(nodes.size() >= 2U && nodes.front().fixed && nodes.back().fixed && std::ranges::all_of(nodes, usable)
                               && std::ranges::adjacent_find(nodes, std::ranges::greater_equal{}, &rhino_surface_node::parameter) == nodes.end(),
        values::Rhino_error::invalid)
        .and_then([&] { return values::product_of(std::array{nodes.size() - 1UZ, 1UZ << static_cast<unsigned>(options.levels - 1)}); })
        .and_then([&](std::size_t segments) { return values::require(segments < capacity, values::Rhino_error::out_of_range).transform([segments] { return segments + 1UZ; }); })
        .and_then([&](std::size_t count) {
            Surface_path path;
            auto& [points, parameters, anchors] = path;
            return values::require(points.Reserve(count) && parameters.Reserve(count) && anchors.Reserve(nodes.size()), values::Rhino_error::out_of_memory)
                .and_then([&] {
                    std::ranges::for_each(std::views::enumerate(nodes), [&](const auto& row) {
                        const auto& [index, node] = row;
                        points.Append(ON_2dPoint{node.uv.x, node.uv.y});
                        parameters.Append(node.parameter);
                        std::ranges::for_each(node.fixed ? std::optional{static_cast<int>(index)} : std::nullopt, [&anchors](int anchor) { anchors.Append(anchor); });
                    });
                    const auto fixed = anchors.Count();
                    return values::require(RhinoCurveOnSurfaceSolver(surface, points, anchors, parameters, tolerances, options.periodic, options.levels), values::Rhino_error::declined).and_then([&] {
                        return values::require(points.UnsignedCount() == count && parameters.UnsignedCount() == count && anchors.Count() == fixed
                                                   && std::ranges::all_of(anchors, [count](int anchor) { return anchor >= 0 && std::cmp_less(anchor, count); })
                                                   && std::ranges::all_of(points, &ON_2dPoint::IsValid),
                            values::Rhino_error::failed);
                    });
                })
                .transform([&path] { return std::move(path); });
        });
}

auto samples_of(const Surface_path& path, std::span<const rhino_surface_node> nodes) -> std::vector<rhino_surface_sample> {
    const auto sample = [](const ON_2dPoint& uv, double parameter) static { return rhino_surface_sample{.uv = {.x = uv.x, .y = uv.y}, .parameter = parameter, .node = -1, .reserved = 0U}; };
    auto rows = std::views::zip_transform(sample, path.uv, path.parameters) | std::ranges::to<std::vector>();
    auto fixed = std::views::indices(static_cast<int>(nodes.size())) | std::views::filter([nodes](int node) { return nodes[static_cast<std::size_t>(node)].fixed; });
    std::ranges::for_each(std::views::zip(fixed, path.anchors), [&rows](const auto& pair) {
        const auto& [node, anchor] = pair;
        rows[static_cast<std::size_t>(anchor)].node = node;
    });
    return rows;
}

auto solve_curve(
    const ON_Surface& surface, std::span<const rhino_surface_node> nodes, const rhino_surface_curve_options& options, std::optional<const rhino_rows&> samples, std::optional<void*&> curve)
    -> std::expected<void, values::Rhino_error> {
    return values::require(!curve || ON_IsValidPositiveNumber(options.fitting_tolerance), values::Rhino_error::invalid)
        .and_then([&options] { return level_tolerances(options); })
        .and_then([&](ON_SimpleArray<double> tolerances) { return solve(surface, nodes, std::move(tolerances), options); })
        .and_then([&](const Surface_path& path) {
            return values::decode_optional(curve, [&](void*&) {
                return values::adopt(std::unique_ptr<ON_NurbsCurve>{RhinoFitPointsOnSurface(surface, path.uv, options.fitting_tolerance, options.periodic)});
            }).transform([&](std::optional<std::unique_ptr<ON_Geometry>> fitted) {
                std::ranges::for_each(samples, [&](const rhino_rows& receiver) { values::deliver(receiver, samples_of(path, nodes)); });
                std::ranges::for_each(fitted, [&curve](std::unique_ptr<ON_Geometry>& geometry) { *curve = geometry.release(); });
            });
        });
}

}

extern "C" rhino_status rhino_surface_curve_solve(
    const void* surface, const rhino_surface_node* _Nullable nodes, size_t count, const rhino_surface_curve_options* options, rhino_rows samples, void* _Nullable* _Nullable curve) noexcept {
    const auto fitted = borrowed(curve);
    std::ranges::for_each(fitted, [](void*& out) static noexcept { out = nullptr; });
    return values::boundary(
        [&, receiver = values::receiver_of(samples)](const rhino_surface_curve_options& request) {
            return values::build_from([&](const ON_Surface& base, std::span<const rhino_surface_node> rough) { return solve_curve(base, rough, request, receiver, fitted); },
                values::as<ON_Surface>(surface),
                values::elements_of(nodes, count));
        },
        borrowed(options));
}

}
