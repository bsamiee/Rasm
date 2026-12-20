#include "rhino/modeling/deformation/cages.h"

#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <memory>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "bench/deterministic_lcg.hpp"
#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "deformation.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"

namespace bench::modeling {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr int cage_order = 4;
constexpr double refined_fraction = 0.37;
constexpr double cage_extent = 10.0;
constexpr int samples_per_axis = 7;
constexpr std::size_t point_width = sizeof(ON_4dPoint) / sizeof(double);

// --- [OPERATIONS] ----------------------------------------------------------------------

auto compare_cage(const ON_NurbsCage& source, const rhino_cage_definition& refined) -> std::expected<void, std::string> {
    const rhino_control_definition control{.kind = rhino_control_kind_cage, .reserved = 0U, .geometry = {.cage = refined}};
    std::unique_ptr<ON_Geometry> geometry;
    const auto created = rhino_morph_control_create(&control, nullptr, 0U, std::out_ptr(geometry));
    const auto compare = [&](const ON_MorphControl& actual) -> std::expected<void, std::string> {
        const auto sample = [&source](int axis, int step) { return source.Domain(axis).ParameterAt(static_cast<double>(step) / (samples_per_axis - 1)); };
        const auto grid = lattice_indices({samples_per_axis, samples_per_axis, samples_per_axis});
        const auto mismatch = std::ranges::find_if_not(grid, [&](const auto& cell) {
            const auto& [r_index, s_index, t_index] = cell;
            const ON_3dPoint uvw{sample(0, r_index), sample(1, s_index), sample(2, t_index)};
            return source.PointAt(uvw).DistanceTo(actual.m_nurbs_cage.PointAt(uvw)) <= ON_SQRT_EPSILON * cage_extent;
        });
        return mismatch == grid.end() ? std::expected<void, std::string>{} : std::unexpected{std::format("Refinement changed the cage geometry at grid cell {}", *mismatch)};
    };
    return rhino::values::outcome_of(created)
        .and_then([&] { return rhino::values::present(ON_MorphControl::Cast(geometry.get()), rhino::values::Rhino_error::mismatched); })
        .transform_error([](rhino::values::Rhino_error) static { return std::string{"Rhino refused the refined control lattice or knot vectors"}; })
        .and_then(compare);
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto cage_refine(benchmark::State& state, Cage_axis axis) -> void {
    const int direction = std::to_underlying(axis);
    const auto side = static_cast<int>(state.range(0));
    const ON_BoundingBox box{ON_3dPoint{-cage_extent, -cage_extent, -cage_extent}, ON_3dPoint{cage_extent, cage_extent, cage_extent}};
    ON_NurbsCage source{box, cage_order, cage_order, cage_order, side, side, side};
    Deterministic_lcg lcg{deformation_seed ^ static_cast<std::uint32_t>(side)};
    const auto at = [&](int step) { return -cage_extent + 2.0 * cage_extent * step / (side - 1) + lcg.next_signed_unit() * 0.25; };
    std::vector<double> coordinates;
    coordinates.reserve(point_width * static_cast<std::size_t>(source.CVCount()));
    const auto prepared = rhino::values::each(lattice_indices({side, side, side}), [&](const auto& cell) {
        const auto& [r, s, t] = cell;
        const std::array cv{at(r), at(s), at(t), 1.0};
        coordinates.append_range(cv);
        return rhino::values::require(source.SetCV(r, s, t, ON::homogeneous_rational, cv.data()), rhino::values::Rhino_error::invalid);
    });
    const auto refine = [&] {
        const auto axis_knots = [&source](int dim) { return std::views::indices(source.KnotCount(dim)) | std::views::transform([&source, dim](int index) { return source.Knot(dim, index); }); };
        const auto knots = std::views::concat(axis_knots(0), axis_knots(1), axis_knots(2)) | std::ranges::to<std::vector>();
        const auto knot = source.Domain(direction).ParameterAt(refined_fraction);
        const auto along = axis_knots(direction);
        const auto prior = std::ranges::fold_left(std::views::indices(direction), 0, [&source](int sum, int dim) { return sum + source.KnotCount(dim); });
        const auto insertion = static_cast<std::size_t>(prior + (std::ranges::upper_bound(along, knot) - along.begin()));
        const std::span input{knots};
        const auto expected = std::views::concat(input.first(insertion), std::views::single(knot), input.subspan(insertion)) | std::ranges::to<std::vector>();
        const auto frame = ON_Xform::TranslationTransformation(box.Min() - ON_3dPoint::Origin) * ON_Xform::DiagonalTransformation(box.Diagonal());
        const rhino_cage_definition definition{
            .dimensions =
                {.unit_to_world = std::bit_cast<rhino_xform>(frame), .order = {cage_order, cage_order, cage_order}, .cv_count = {side, side, side}, .rational = source.IsRational(), .reserved = {}},
            .homogeneous_points = coordinates.data(),
            .coordinate_count = coordinates.size(),
            .knots = knots.data(),
            .knot_count = knots.size(),
            .localizers = nullptr,
            .localizer_size = 0U
        };
        rhino_cage cage{};
        ON_SimpleArray<double> points;
        ON_SimpleArray<double> parameters;
        const auto read = [&] -> std::expected<rhino_cage_definition, std::string> {
            record_digest(state, digest(expected));
            const std::array counts{side + (axis == Cage_axis::r), side + (axis == Cage_axis::s), side + (axis == Cage_axis::t)};
            const auto [r, s, t] = counts;
            const bool same_layout =
                std::ranges::equal(cage.cv_count, counts) && std::ranges::equal(cage.order, definition.dimensions.order) && points.UnsignedCount() == point_width * static_cast<std::size_t>(r * s * t);
            const std::string_view issue = !std::ranges::equal(parameters, expected) ? "Refinement changed knots outside the insertion" : !same_layout ? "Refinement changed the control layout" : "";
            const rhino_cage_definition refined{
                .dimensions = cage,
                .homogeneous_points = points.Array(),
                .coordinate_count = points.UnsignedCount(),
                .knots = parameters.Array(),
                .knot_count = parameters.UnsignedCount(),
                .localizers = nullptr,
                .localizer_size = 0U
            };
            return issue.empty() ? std::expected<rhino_cage_definition, std::string>{refined} : std::unexpected{std::string{issue}};
        };
        return measure_deformation(state, [&] { return rhino_cage_refine(&definition, direction, knot, 1, &cage, &points, &parameters); })
            .and_then(read)
            .and_then([&](const rhino_cage_definition& refined) { return compare_cage(source, refined); });
    };
    const auto outcome = prepared.and_then([&] { return rhino::values::require(source.IsValid(), rhino::values::Rhino_error::invalid); })
                             .transform_error([](rhino::values::Rhino_error) static { return std::string{"ON_NurbsCage refused the cage fixture"}; })
                             .and_then(refine);
    verify_oracle(state, outcome.has_value(), outcome ? std::string_view{} : std::string_view{outcome.error()});
    processed(state, source.CVCount(), std::span{coordinates}.size_bytes());
}

}
