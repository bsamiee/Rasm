#include "rhino/modeling/proximity.h"

#include <benchmark/state.h>

#include <algorithm>
#include <bit>
#include <cstdint>
#include <format>
#include <ranges>

#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "deformation.hpp"
#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"

namespace bench::modeling {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr double half_span = 5.0;
constexpr double dome_curvature = 0.05;
constexpr double apex_gap = 2.5;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto paraboloid_of(int cells, double sign, double lift) -> ON_Mesh {
    const int side = cells + 1;
    const auto at = [cells](int step) { return -half_span + (2.0 * half_span * static_cast<double>(step) / static_cast<double>(cells)); };
    ON_Mesh mesh{cells * cells * 2, side * side, false, false};
    const bool placed = std::ranges::all_of(std::views::indices(side * side), [&](int index) {
        const double x = at(index % side);
        const double y = at(index / side);
        return mesh.SetVertex(index, ON_3dPoint{x, y, lift + (sign * dome_curvature * ((x * x) + (y * y)))});
    });
    const bool faced = placed && std::ranges::all_of(std::views::indices(cells * cells), [&](int cell) {
        const int corner = ((cell / cells) * side) + (cell % cells);
        return mesh.SetTriangle(2 * cell, corner, corner + 1, corner + side + 1) && mesh.SetTriangle((2 * cell) + 1, corner, corner + side + 1, corner + side);
    });
    return faced ? mesh : ON_Mesh{};
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto closest_points(benchmark::State& state, Proximity_mode mode) -> void {
    const auto cells = static_cast<int>(state.range(0));
    const bool threaded = mode == Proximity_mode::threaded;
    const ON_Mesh lower = paraboloid_of(cells, -1.0, 0.0);
    const ON_Mesh upper = paraboloid_of(cells, 1.0, apex_gap);
    constexpr rhino_cancellation none{};
    const bool built = lower.FaceCount() == cells * cells * 2 && upper.FaceCount() == cells * cells * 2 && rhino_search_tree_build(&lower, none) == rhino_status_done
                       && rhino_search_tree_build(&upper, none) == rhino_status_done;
    verify_oracle(state, built, "rhino_search_tree_build refused the paraboloid mesh pair");
    rhino_mesh_proximity pair{};
    const auto last = measure(state, [&] { return rhino_closest_points_read(&lower, &upper, ON_UNSET_VALUE, threaded, &pair); });
    const auto first = std::bit_cast<ON_3dPoint>(pair.a.point);
    const auto second = std::bit_cast<ON_3dPoint>(pair.b.point);
    verify_oracle(state, rhino_status_done, last);
    verify_oracle(state,
        first.DistanceTo(ON_3dPoint::Origin) <= ON_ZERO_TOLERANCE && second.DistanceTo(ON_3dPoint{0.0, 0.0, apex_gap}) <= ON_ZERO_TOLERANCE,
        std::format("closest pair ({}, {}, {}) to ({}, {}, {}) misses the apex pair (0, 0, 0) to (0, 0, {})", first.x, first.y, first.z, second.x, second.y, second.z, apex_gap));
    verify_oracle(state, apex_gap, first.DistanceTo(second), ON_ZERO_TOLERANCE);
    const auto faces = std::int64_t{lower.FaceCount()} + upper.FaceCount();
    processed(state, faces, faces * static_cast<std::int64_t>(sizeof(ON_MeshFace)));
}

}
