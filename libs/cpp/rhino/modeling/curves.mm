#include "rhino/modeling/curves.h"

#include <magic_enum/magic_enum.hpp>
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

// --- [MODELS] --------------------------------------------------------------------------

struct Offset_step {
    std::unique_ptr<ON_NurbsCurve> curve;
    std::vector<double> splits;
    double max_error;
};

struct Refinement_state {
    std::uint32_t remaining;
    double previous_error{std::numeric_limits<double>::infinity()};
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
        return std::ranges::fold_left(probes, std::expected<double, values::Rhino_error>{0.0}, [&](auto held, double parameter) {
            return held.and_then([&](double worst) { return probe_deviation(offset, parameter).transform([worst](double error) { return std::max(worst, error); }); });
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
                return span_max_deviation(*step.curve, probes).and_then([&](double error) {
                    const auto split = error > tolerance ? std::optional{span.Mid()} : std::nullopt;
                    return values::require(!split || span.Includes(*split, true), values::Rhino_error::declined).transform([&] {
                        step.max_error = std::max(step.max_error, error);
                        step.splits.append_range(split);
                    });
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
    std::uint32_t max_refinements,
    values::Cancellation& cancellation) -> std::expected<std::unique_ptr<ON_Geometry>, values::Rhino_error> {
    const auto capacity = static_cast<std::size_t>(path.CVCount()) + std::clamp(static_cast<std::size_t>(path.SpanCount()) * 32UZ, 256UZ, 8192UZ);
    std::unique_ptr<ON_NurbsCurve> accepted;
    const auto step = [&](Refinement_state state) -> std::expected<std::optional<Refinement_state>, values::Rhino_error> {
        return offset_pass(surface, path, heights, stations, tolerance, cancellation).and_then([&](Offset_step current) {
            const auto before = path.CVCount();
            const auto refine = [&] {
                return values::require(
                    state.remaining > 0U && current.max_error < state.previous_error && static_cast<std::size_t>(before) + current.splits.size() <= capacity, values::Rhino_error::declined)
                    .and_then([&] {
                        return values::each(current.splits, [&](double middle) { return values::require(!cancellation.requested() && path.InsertKnot(middle, 1), values::Rhino_error::declined); });
                    })
                    .and_then([&] { return values::require(path.CVCount() > before, values::Rhino_error::declined); })
                    .transform([&] { return std::optional{Refinement_state{.remaining = state.remaining - 1U, .previous_error = current.max_error}}; });
            };
            return current.splits.empty() ? values::require(!cancellation.requested(), values::Rhino_error::declined).transform([&] {
                accepted = std::move(current.curve);
                return std::optional<Refinement_state>{};
            })
                                          : refine();
        });
    };
    return converge(step({.remaining = max_refinements > 0U ? max_refinements : 10U}), step).and_then([&] { return values::adopt(std::move(accepted)); });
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

auto offset_normal(const ON_NurbsCurve& curve, const rhino_curve_offset& offset, std::uint32_t max_refinements = 0U, rhino_cancellation asked = {})
    -> std::expected<std::unique_ptr<ON_Geometry>, values::Rhino_error> {
    values::Cancellation cancellation{asked};
    return values::build_from(
        [&](const ON_Surface& surface, std::span<const rhino_height> heights, double tolerance) {
            return height_spline(curve, heights, cancellation).and_then([&](const std::unique_ptr<ON_NurbsCurve>& spline) {
                ON_NurbsCurve path{curve};
                return values::require(spline->Domain() == path.Domain(), values::Rhino_error::mismatched)
                    .and_then([&] { return values::require(path.Degree() >= spline->Degree() || path.IncreaseDegree(spline->Degree()), values::Rhino_error::failed); })
                    .and_then([&] { return offset_within(surface, path, *spline, heights, tolerance, max_refinements, cancellation); });
            });
        },
        values::as<ON_Surface>(offset.surface),
        values::elements_of(offset.heights, offset.height_count),
        values::positive(offset.tolerance));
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

// --- [OVERLAPS]

auto overlaps(const ON_SimpleArray<const ON_Geometry*>& geometries, const rhino_overlap& options, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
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
                    std::unique_ptr<ON_Curve> owned{replacement ? replacement->DuplicateCurve() : nullptr};
                    return values::require(!replacement || owned != nullptr, values::Rhino_error::out_of_memory).transform([&] { return std::move(owned); });
                };
                return values::require(!cancellation.requested(), values::Rhino_error::declined)
                    .and_then([&] { return values::traverse(affected, retain); })
                    .and_then([&](std::vector<std::unique_ptr<ON_Curve>> held) {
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
                        return values::require(!cancellation.requested(), values::Rhino_error::declined).transform([&] {
                            values::deliver(receiver, rows);
                            std::ranges::for_each(held, &std::unique_ptr<ON_Curve>::release);
                        });
                    });
            });
        },
        values::plane_of(options.plane),
        values::positive(options.tolerance),
        values::enumerator_of(options.mode).transform([](rhino_overlap_mode mode) static { return static_cast<RhinoOverlapMode>(mode); }));
}

// --- [SURFACE_CURVES]

auto solve(const ON_Surface& surface, std::span<const rhino_surface_node> nodes, ON_SimpleArray<double> tolerances, bool periodic)
    -> std::expected<std::vector<rhino_surface_node>, values::Rhino_error> {
    return values::require(nodes.size() >= 2U && nodes.front().fixed && nodes.back().fixed
                               && std::ranges::all_of(nodes, [](const rhino_surface_node& node) static { return ON_IsValid(node.uv.x) && ON_IsValid(node.uv.y) && ON_IsValid(node.parameter); })
                               && std::ranges::all_of(tolerances, [](double tolerance) static { return ON_IsValid(tolerance); })
                               && std::ranges::adjacent_find(nodes, std::ranges::greater_equal{}, &rhino_surface_node::parameter) == nodes.end(),
        values::Rhino_error::invalid)
        .and_then([&] { return values::product_of(std::array{nodes.size() - 1UZ, 1UZ << (tolerances.UnsignedCount() - 1U)}); })
        .and_then([](std::size_t segments) {
            return values::require(std::cmp_less(segments, std::numeric_limits<int>::max()), values::Rhino_error::out_of_range).transform([segments] { return segments + 1U; });
        })
        .and_then([&](std::size_t count) {
            ON_SimpleArray<ON_2dPoint> points;
            ON_SimpleArray<double> parameters;
            ON_SimpleArray<int> indices;
            return values::require(points.Reserve(count) != nullptr && parameters.Reserve(count) != nullptr && indices.Reserve(nodes.size()) != nullptr, values::Rhino_error::out_of_memory)
                .and_then([&] {
                    std::ranges::for_each(nodes, [&](const rhino_surface_node& node) {
                        points.Append(ON_2dPoint{node.uv.x, node.uv.y});
                        parameters.Append(node.parameter);
                    });
                    const auto fixed_at = [nodes](std::size_t index) { return nodes[index].fixed; };
                    std::ranges::for_each(std::views::indices(nodes.size()) | std::views::filter(fixed_at), [&](std::size_t index) { indices.Append(static_cast<int>(index)); });
                    const int fixed = indices.Count();
                    return values::require(RhinoCurveOnSurfaceSolver(surface, points, indices, parameters, tolerances, periodic, tolerances.Count()), values::Rhino_error::declined).and_then([&] {
                        return values::require(points.UnsignedCount() == count && parameters.UnsignedCount() == count && indices.Count() == fixed && indices[0] == 0
                                                   && *indices.Last() == points.Count() - 1 && std::ranges::adjacent_find(indices, std::ranges::greater_equal{}) == indices.end()
                                                   && std::ranges::adjacent_find(parameters, std::ranges::greater_equal{}) == parameters.end()
                                                   && std::ranges::all_of(parameters, [](double parameter) static { return ON_IsValid(parameter); })
                                                   && std::ranges::all_of(points, &ON_2dPoint::IsValid),
                            values::Rhino_error::failed);
                    });
                })
                .transform([&] {
                    const auto node = [](ON_2dPoint uv, double parameter) static { return rhino_surface_node{.uv = {.x = uv.x, .y = uv.y}, .parameter = parameter, .fixed = false, .reserved = {}}; };
                    auto output = std::views::zip_transform(node, points, parameters) | std::ranges::to<std::vector>();
                    std::ranges::for_each(indices, [&output](int position) { output[static_cast<std::size_t>(position)].fixed = true; });
                    return output;
                });
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [EDITS]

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
            return values::as<ON_NurbsCurve>(curve).and_then([&](const ON_NurbsCurve& source) { return offset_normal(source, stated, max_refinements, cancellation); });
        },
        values::borrowed(offset));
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

extern "C" rhino_status rhino_overlaps_read(const void* geometries, const rhino_overlap* options, rhino_rows fates) noexcept {
    return values::boundary(overlaps, values::borrowed(static_cast<const ON_SimpleArray<const ON_Geometry*>*>(geometries)), values::borrowed(options), values::receiver_of(fates));
}

// --- [SURFACE_CURVES]

extern "C" rhino_status rhino_surface_curve_solve(
    const void* surface, const rhino_surface_node* nodes, size_t count, const double* _Nullable tolerances, int32_t levels, bool periodic, rhino_rows solved) noexcept {
    return values::boundary(
        [surface, nodes, count, tolerances, levels, periodic](const rhino_rows& receiver) {
            return values::build_from(
                [&](const ON_Surface& base, std::span<const rhino_surface_node> rough, ON_SimpleArray<double> accuracies) {
                    return solve(base, rough, std::move(accuracies), periodic).transform([&](const std::vector<rhino_surface_node>& refined) { values::deliver(receiver, refined); });
                },
                values::as<ON_Surface>(surface),
                values::elements_of(nodes, count),
                values::require(levels >= 1 && levels < std::numeric_limits<int>::digits, values::Rhino_error::out_of_range).and_then([&] {
                    return tolerances == nullptr
                               ? values::simple_array_of(std::views::repeat(0.0, levels))
                               : values::elements_of(tolerances, static_cast<std::size_t>(levels)).and_then([](std::span<const double> rows) static { return values::simple_array_of(rows); });
                }));
        },
        values::receiver_of(solved));
}

}
