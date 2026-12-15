#include "rhino/modeling/curves/surface_curves.h"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <ranges>
#include <span>
#include <vector>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

namespace rhino::modeling {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto solve(const ON_Surface& surface, std::span<const rasm_rhino_surface_node> nodes, std::span<const double> tolerances, std::int32_t levels, bool periodic)
    -> std::expected<std::vector<rasm_rhino_surface_node>, values::Rhino_error> {
    return values::require(nodes.size() >= 2U && nodes.front().fixed && nodes.back().fixed
                               && std::ranges::all_of(nodes, [](const rasm_rhino_surface_node& node) static { return ON_IsValid(node.uv.x) && ON_IsValid(node.uv.y) && ON_IsValid(node.parameter); })
                               && std::ranges::all_of(tolerances, [](double tolerance) static { return ON_IsValid(tolerance); })
                               && std::ranges::adjacent_find(nodes, std::ranges::greater_equal{}, &rasm_rhino_surface_node::parameter) == nodes.end(),
        values::Rhino_error::invalid)
        .and_then([&] {
            return values::require(
                levels >= 1 && nodes.size() - 1U <= static_cast<std::size_t>(std::numeric_limits<int>::max() >> std::min(levels, std::numeric_limits<int>::digits)), values::Rhino_error::out_of_range);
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
