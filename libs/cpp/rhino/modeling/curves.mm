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

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr values::Correspondence overlap_modes{
    values::Row{.encoded = rhino_overlap_mode_whole_curves, .decoded = RhinoOverlapMode::WholeCurves},
    values::Row{.encoded = rhino_overlap_mode_segments, .decoded = RhinoOverlapMode::Segments},
    values::Row{.encoded = rhino_overlap_mode_partial, .decoded = RhinoOverlapMode::Partial}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [EDITS]

auto offset_within(const ON_Surface& surface, ON_NurbsCurve& path, const ON_NurbsCurve& heights, std::span<const rhino_height> stations, double tolerance)
    -> std::expected<std::unique_ptr<ON_Geometry>, values::Rhino_error> {
    return values::simple_array_of(std::views::indices(path.CVCount()), [&path](int index) { return path.GrevilleAbcissa(index); }).and_then([&](const ON_SimpleArray<double>& abscissae) {
        std::unique_ptr<ON_NurbsCurve> offset{RhinoOffsetCurveNormal(&surface, &path, abscissae, &heights)};
        const auto deviates = [&](double parameter) {
            const auto source = path.PointAt(parameter);
            ON_2dPoint foot{ON_2dPoint::NanPoint};
            ON_3dPoint base{ON_3dPoint::NanPoint};
            ON_3dVector normal{ON_3dVector::NanVector};
            return values::require(surface.GetClosestPoint(source, &foot.x, &foot.y) && surface.EvNormal(foot.x, foot.y, base, normal), values::Rhino_error::declined).and_then([&] {
                const auto height = heights.PointAt(parameter).x;
                const auto actual = offset->PointAt(parameter);
                return values::require(
                    source.IsValid() && base.IsValid() && normal.IsUnitVector() && actual.IsValid() && ON_IsValid(height) && source.DistanceTo(base) <= tolerance, values::Rhino_error::declined)
                    .transform([&] { return (base + height * normal).DistanceTo(actual) > tolerance; });
            });
        };
        const auto fits = [&](auto probes) {
            return std::ranges::fold_left(probes, std::expected<bool, values::Rhino_error>{true}, [&](auto held, double parameter) {
                return held.and_then([&](bool within) { return deviates(parameter).transform([within](bool off) { return within && !off; }); });
            });
        };
        return values::require(offset != nullptr && offset->IsValid(), values::Rhino_error::declined)
            .and_then([&] {
                return values::filled(std::vector<double>(static_cast<std::size_t>(path.SpanCount()) + 1U), values::Rhino_error::failed, [&path](std::vector<double>& knots) {
                    return path.GetSpanVector(knots.data());
                });
            })
            .and_then([&](const std::vector<double>& knots) {
                return values::traverse(knots | std::views::adjacent_transform<2>([](double start, double end) static { return ON_Interval{start, end}; }), [&](const ON_Interval& span) {
                    const auto first = std::ranges::lower_bound(stations, span.Min(), {}, &rhino_height::parameter);
                    const auto last = std::ranges::upper_bound(stations, span.Max(), {}, &rhino_height::parameter);
                    const auto interior = std::views::iota(1, path.Order()) | std::views::transform([&](int share) { return span.ParameterAt(static_cast<double>(share) / path.Order()); });
                    return fits(std::views::concat(interior, std::ranges::subrange(first, last) | std::views::transform(&rhino_height::parameter)))
                        .and_then([&](bool within) -> std::expected<std::optional<double>, values::Rhino_error> {
                            return within ? std::expected<std::optional<double>, values::Rhino_error>{std::nullopt}
                                          : values::require(span.Includes(span.Mid(), true), values::Rhino_error::declined).transform([&] { return std::optional{span.Mid()}; });
                        });
                });
            })
            .and_then([&](const std::vector<std::optional<double>>& splits) {
                return std::ranges::none_of(splits, &std::optional<double>::has_value) ? values::adopt(std::move(offset)) : values::each(splits | std::views::join, [&path](double middle) {
                    return values::require(path.InsertKnot(middle, 1), values::Rhino_error::declined);
                }).and_then([&] { return offset_within(surface, path, heights, stations, tolerance); });
            });
    });
}

auto offset_normal(const ON_Surface& surface, const ON_NurbsCurve& curve, std::span<const rhino_height> heights, double tolerance) -> std::expected<std::unique_ptr<ON_Geometry>, values::Rhino_error> {
    const auto domain = curve.Domain();
    return values::require(!heights.empty() && std::in_range<int>(heights.size()), values::Rhino_error::out_of_range)
        .and_then([&] {
            return values::require(std::ranges::all_of(heights, [](const rhino_height& height) { return ON_IsValid(height.parameter) && ON_IsValid(height.distance); })
                                       && std::ranges::adjacent_find(heights, std::ranges::greater_equal{}, &rhino_height::parameter) == heights.end(),
                values::Rhino_error::invalid);
        })
        .and_then([&] { return values::require(curve.Dimension() == 3 && domain.Includes(heights.front().parameter) && domain.Includes(heights.back().parameter), values::Rhino_error::mismatched); })
        .and_then([&] -> std::expected<std::unique_ptr<ON_NurbsCurve>, values::Rhino_error> {
            const bool linear = !curve.IsClosed() && heights.size() == 2U && !domain.Includes(heights.front().parameter, true) && !domain.Includes(heights.back().parameter, true);
            const auto ramp = [&] {
                const std::array ends{ON_3dPoint{heights.front().distance, 0.0, 0.0}, ON_3dPoint{heights.back().distance, 0.0, 0.0}};
                auto made = std::make_unique<ON_NurbsCurve>();
                return values::require(made->CreateClampedUniformNurbs(1, static_cast<int>(ends.size()), static_cast<int>(ends.size()), ends.data()) && made->SetDomain(domain.Min(), domain.Max()),
                    values::Rhino_error::failed)
                    .transform([&] { return std::move(made); });
            };
            return linear ? ramp() : values::simple_array_of(heights, [](const rhino_height& height) {
                return MakeRadiusSplineData{.m_t = height.parameter, .m_distance = height.distance};
            }).and_then([&](ON_SimpleArray<MakeRadiusSplineData> data) -> std::expected<std::unique_ptr<ON_NurbsCurve>, values::Rhino_error> {
                std::unique_ptr<ON_NurbsCurve> spline{RhinoMakeRadiusSpline(domain, std::move(data), curve.IsClosed())};
                return values::require(spline != nullptr, values::Rhino_error::declined).transform([&] { return std::move(spline); });
            });
        })
        .and_then([&](const std::unique_ptr<ON_NurbsCurve>& spline) {
            ON_NurbsCurve path{curve};
            return values::require(spline->Domain() == domain, values::Rhino_error::mismatched)
                .and_then([&] { return values::require(path.Degree() >= spline->Degree() || path.IncreaseDegree(spline->Degree()), values::Rhino_error::failed); })
                .and_then([&] { return offset_within(surface, path, *spline, heights, tolerance); });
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
            [&](magic_enum::enum_constant<rhino_curve_edit_kind_offset_normal>) {
                const auto& [surface, heights, height_count, tolerance] = edit.data.offset;
                return values::build_from([&](const ON_Surface& base, std::span<const rhino_height> stations, double accuracy) { return offset_normal(base, curve, stations, accuracy); },
                    values::as<ON_Surface>(surface),
                    values::elements_of(heights, height_count),
                    values::positive(tolerance));
            },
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
        overlap_modes.decode(options.mode));
}

// --- [SURFACE_CURVES]

auto solve(const ON_Surface& surface, std::span<const rhino_surface_node> nodes, std::span<const double> tolerances, std::int32_t levels, bool periodic)
    -> std::expected<std::vector<rhino_surface_node>, values::Rhino_error> {
    return values::require(nodes.size() >= 2U && nodes.front().fixed && nodes.back().fixed
                               && std::ranges::all_of(nodes, [](const rhino_surface_node& node) static { return ON_IsValid(node.uv.x) && ON_IsValid(node.uv.y) && ON_IsValid(node.parameter); })
                               && std::ranges::all_of(tolerances, [](double tolerance) static { return ON_IsValid(tolerance); })
                               && std::ranges::adjacent_find(nodes, std::ranges::greater_equal{}, &rhino_surface_node::parameter) == nodes.end(),
        values::Rhino_error::invalid)
        .and_then([&] { return values::product_of(std::views::repeat(2UZ, levels - 1), nodes.size() - 1U); })
        .and_then([](std::size_t segments) {
            return values::require(std::cmp_less(segments, std::numeric_limits<int>::max()), values::Rhino_error::out_of_range).transform([segments] { return segments + 1U; });
        })
        .and_then([&](std::size_t count) {
            const auto fixed = std::views::indices(static_cast<int>(nodes.size()))
                               | std::views::filter([nodes](int position) { return nodes[static_cast<std::size_t>(position)].fixed; })
                               | std::ranges::to<std::vector>();
            return values::build_from(
                [&](ON_SimpleArray<ON_2dPoint> points, ON_SimpleArray<int> indices, ON_SimpleArray<double> parameters, ON_SimpleArray<double> accuracy) {
                    return values::require(points.Reserve(count) != nullptr && parameters.Reserve(count) != nullptr, values::Rhino_error::out_of_memory)
                        .and_then([&] { return values::require(RhinoCurveOnSurfaceSolver(surface, points, indices, parameters, accuracy, periodic, levels), values::Rhino_error::declined); })
                        .and_then([&] {
                            return values::require(
                                points.UnsignedCount() == count && parameters.UnsignedCount() == count && indices.UnsignedCount() == fixed.size() && indices[0] == 0 && indices.Last() != nullptr
                                    && *indices.Last() == points.Count() - 1 && std::ranges::adjacent_find(indices, std::ranges::greater_equal{}) == indices.end()
                                    && std::ranges::adjacent_find(parameters, std::ranges::greater_equal{}) == parameters.end()
                                    && std::ranges::all_of(parameters, [](double parameter) static { return ON_IsValid(parameter); }) && std::ranges::all_of(points, &ON_2dPoint::IsValid),
                                values::Rhino_error::failed);
                        })
                        .transform([&] {
                            auto output =
                                std::views::zip_transform(
                                    [](ON_2dPoint uv, double parameter) static { return rhino_surface_node{.uv = {.x = uv.x, .y = uv.y}, .parameter = parameter, .fixed = false, .reserved = {}}; },
                                    points,
                                    parameters)
                                | std::ranges::to<std::vector>();
                            std::ranges::for_each(indices, [&output](int position) { output[static_cast<std::size_t>(position)].fixed = true; });
                            return output;
                        });
                },
                values::simple_array_of(nodes, [](const rhino_surface_node& node) static { return ON_2dPoint{node.uv.x, node.uv.y}; }),
                values::simple_array_of(fixed),
                values::simple_array_of(nodes, &rhino_surface_node::parameter),
                tolerances.empty() ? values::simple_array_of(std::views::repeat(0.0, levels)) : values::simple_array_of(tolerances));
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [EDITS]

extern "C" rhino_status rhino_curve_edit_apply(const void* curve, const rhino_curve_edit* edit, void* _Nullable* _Nonnull result) noexcept {
    return values::boundary(
        values::borrowed(result),
        [curve](const rhino_curve_edit& stated) { return values::build_from([&stated](const ON_NurbsCurve& source) { return perform_edit(source, stated); }, values::as<ON_NurbsCurve>(curve)); },
        values::borrowed(edit));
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
        [=](const rhino_rows& receiver) {
            return values::build_from(
                [&](const ON_Surface& base, std::span<const rhino_surface_node> rough, std::span<const double> accuracies) {
                    return solve(base, rough, accuracies, levels, periodic).transform([&](const std::vector<rhino_surface_node>& refined) { values::deliver(receiver, refined); });
                },
                values::as<ON_Surface>(surface),
                values::elements_of(nodes, count),
                values::require(levels >= 1 && levels < std::numeric_limits<int>::digits, values::Rhino_error::out_of_range).and_then([&] {
                    return values::elements_of(tolerances, tolerances == nullptr ? 0UZ : static_cast<std::size_t>(levels));
                }));
        },
        values::receiver_of(solved));
}

}
