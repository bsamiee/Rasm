#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#else
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { simulation_neighbor_grid_most_in_row = 128, simulation_neighbor_grid_most_shells = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct simulation_neighbor_grid {
    packed_float3 lower PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "First corner of the grid. Points beyond it join the nearest cell");
    float reach PARAMETER(parameter_unit_meter, 0x1p-126F, __FLT_MAX__, "Side of a cell, the farthest two neighbors can be apart");
    uint32_t cells MEANING("Cells along each axis, one deep for a plane")[3];
    uint32_t stride MEANING("Floats from one point to the next. Nonfinite points follow the last cell in the order");
} simulation_neighbor_grid;

typedef struct simulation_neighbors {
    simulation_neighbor_grid grid;
    uint32_t capacity MEANING("Most points");
} simulation_neighbors;

typedef enum __attribute__((enum_extensibility(closed))) simulation_neighbors_role : uint32_t {
    simulation_neighbors_role_count MEANING("How many points there are, where the GPU counted them. Without it the capacity holds"),
    simulation_neighbors_role_points MEANING("Points in the unit of the grid, one at each stride"),
    simulation_neighbors_role_starts MEANING("Place of the first point of each cell in the order, and one more that ends the last cell"),
    simulation_neighbors_role_order MEANING("Pairs of a cell and a point by cell, those of one cell in the order of the points")
} simulation_neighbors_role;

static_assert(sizeof(simulation_neighbors) == 36U && alignof(simulation_neighbors) == 4U);
static_assert(sizeof(simulation_neighbor_grid) == 32U && alignof(simulation_neighbor_grid) == 4U && __builtin_offsetof(simulation_neighbor_grid, cells) == 16U);

#ifdef __METAL_VERSION__

template <uint Most>
struct Nearest_points {
    metal::array<float, Most> squared;
    metal::array<uint, Most> places;
    uint count = 0U;
    float covered = 0.0F;

    auto full(const uint wanted) const -> bool { return count >= wanted && squared[wanted - 1U] <= covered * covered; }

    [[gnu::always_inline]] auto joined(const uint place, const float distance, const uint wanted) const -> Nearest_points {
        const auto inserted = [&]() __attribute__((always_inline)) {
            Nearest_points next = *this;
            const uint last = metal::min(count, wanted - 1U);
            const uint rank = fold(Steps<Most>(last), 0U, [&](const uint index, const uint held) { return held + uint(squared[index] <= distance); });
            each(Steps<Most>(last - rank), [&](const uint back) {
                next.squared[last - back] = squared[last - back - 1U];
                next.places[last - back] = places[last - back - 1U];
            });
            next.squared[rank] = distance;
            next.places[rank] = place;
            next.count = last + 1U;
            return next;
        };
        return metal::isfinite(distance) && (count < wanted || distance < squared[wanted - 1U]) ? inserted() : *this;
    }
};

struct Neighbor_cells {
    simulation_neighbor_grid grid;

    auto last() const -> uint3 { return uint3(grid.cells[0], grid.cells[1], grid.cells[2]) - 1U; }

    auto at(const float3 point) const -> uint3 {
        const float3 place = (point - float3(grid.lower)) / grid.reach;
        return uint3(metal::clamp(metal::select(float3(0.0F), place, metal::isfinite(place)), 0.0F, float3(last())));
    }

    auto bucket(const uint3 cell) const -> uint { return cell.x + grid.cells[0] * (cell.y + grid.cells[1] * cell.z); }

    template <typename State, typename Step>
    [[gnu::always_inline]] auto rows(const device uint* const offsets, const float3 point, const State initial, const Step step) const -> State {
        const uint3 cell = at(point);
        const uint3 low = metal::subsat(cell, uint3(1U));
        const uint3 high = metal::min(cell + 1U, last());
        const uint2 span = high.yz - low.yz + 1U;
        return fold(Steps<9U>(span.x * span.y), initial, [&](const uint row, const State held) {
            const uint first = bucket(low + uint3(0U, row % span.x, row / span.x));
            return step(row, offsets[first], offsets[first + high.x - low.x + 1U], held);
        });
    }

    template <typename State, typename Step>
    [[gnu::always_inline]] static auto drawn(const uint start, const uint end, const uint seed, const State initial, const Step step) -> State {
        const uint count = metal::subsat(end, start);
        const uint width = count / simulation_neighbor_grid_most_in_row;
        const uint extra = count % simulation_neighbor_grid_most_in_row;
        return fold(
            Steps<simulation_neighbor_grid_most_in_row>(metal::min(count, uint(simulation_neighbor_grid_most_in_row))), initial, [&](const uint at, const State seen) __attribute__((always_inline)) {
                const uint first = start + at * width + metal::min(at, extra);
                const uint span = width + uint(at < extra);
                const uint chosen = span > 1U ? branch(seed, at) % span : 0U;
                return step(first + chosen, float(span), seen);
            });
    }

    template <typename State, typename Step>
    [[gnu::always_inline]] auto sampled(const device uint* const offsets, const float3 point, const uint draw, const State initial, const Step step) const -> State {
        return rows(offsets, point, initial, [&](const uint row, const uint start, const uint end, const State held) { return drawn(start, end, branch(draw, row), held, step); });
    }

    MEANING("Nearest points within a reach of up to simulation_neighbor_grid_most_shells cells, by a distance squared that is infinite for one left out. Shells of cells are read until no nearer "
            "point can "
            "follow, and a random part of a row too full to read") template <uint Most, typename Distance>
    [[gnu::always_inline]] auto nearest(const device uint* const offsets, const float3 point, const float reach, const uint wanted, const uint draw, const Distance squared) const
        -> Nearest_points<Most> {
        constexpr uint widest = 2U * simulation_neighbor_grid_most_shells + 1U;
        const int3 center = int3(at(point));
        const int3 beyond = int3(last());
        const Steps<simulation_neighbor_grid_most_shells + 1U> shells(metal::ceil(reach / grid.reach) + 1.0F);
        return fold(
            shells,
            Nearest_points<Most>{},
            [&](const uint shell, const Nearest_points<Most> found) __attribute__((always_inline)) {
                const int out = int(shell);
                const uint across = 2U * shell + 1U;
                const auto row_read = [&](const uint row, const Nearest_points<Most> held) __attribute__((always_inline)) {
                    const int2 offset = int2(uint2(row % across, row / across)) - out;
                    const int2 beside = center.yz + offset;
                    const bool rim = metal::any(metal::abs(offset) == out);
                    return fold(Steps<2U>(rim ? 1U : 2U), held, [&](const uint side, const Nearest_points<Most> kept) __attribute__((always_inline)) {
                        const int low = metal::max(center.x + (side == 0U ? -out : out), rim ? 0 : -1);
                        const int high = metal::min(center.x + (side == 0U && !rim ? -out : out), beyond.x);
                        const bool inside = metal::all(beside >= 0 && beside <= beyond.yz) && low >= 0 && low <= high;
                        const uint first = bucket(uint3(int3(metal::max(low, 0), metal::clamp(beside, 0, beyond.yz))));
                        const auto met = [&](const uint place, const float, const Nearest_points<Most> known) __attribute__((always_inline)) { return known.joined(place, squared(place), wanted); };
                        return inside ? drawn(offsets[first], offsets[first + uint(high - low) + 1U], branch(draw, first), kept, met) : kept;
                    });
                };
                return with<&Nearest_points<Most>::covered>(fold(Steps<widest * widest>(across * across), found, row_read), float(shell) * grid.reach);
            },
            [&](const Nearest_points<Most>& found) { return !found.full(wanted); });
    }
};

#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

[[gnu::nothrow]] MEANING("Passes that sort points into the cells of a grid, for Neighbor_cells to read") size_t simulation_neighbors_plan(
    const simulation_neighbors* neighbors, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

#endif
