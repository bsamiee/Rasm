#include "meshes.h"

#include <algorithm>
#include <array>
#include <cstddef>
#include <ranges>
#include <span>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "graphics/shading/primitives.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Neighbors {
    std::size_t before;
    std::size_t after;
    float rate;

    static auto of(std::size_t at, std::size_t count) -> Neighbors {
        const auto before = at == 0UZ ? at : at - 1UZ;
        const auto after = std::min(at + 1UZ, count - 1UZ);
        return {.before = before, .after = after, .rate = 1.0F / (3.0F * static_cast<float>(after - before))};
    }
};

struct Cell {
    simd_float4 bounds;
    simd_float2 moved;
};

struct Patch {
    static constexpr auto side = 4UZ;

    std::array<simd_float2, side * side> controls;

    static auto nodes_of(const imaging_warp_mesh& mesh) -> std::span<const simd_float4> { return data::outcomes::borrowed(mesh.nodes, std::size_t{mesh.columns} * mesh.rows); }

    static auto of(const imaging_warp_mesh& mesh, std::size_t column, std::size_t row) -> Patch {
        const auto landing = [nodes = nodes_of(mesh), columns = std::size_t{mesh.columns}](std::size_t across, std::size_t down) { return simd_make_float2(nodes[down * columns + across]); };
        const auto corner = [&](std::size_t right, std::size_t low) {
            const auto at = column + right;
            const auto line = row + low;
            const auto across = Neighbors::of(at, mesh.columns);
            const auto down = Neighbors::of(line, mesh.rows);
            const auto slope = [&](std::size_t along) { return across.rate * (landing(across.after, along) - landing(across.before, along)); };
            const auto node = landing(at, line);
            const auto beside = (right == 0UZ ? 1.0F : -1.0F) * slope(line);
            const auto below = (low == 0UZ ? 1.0F : -1.0F) * down.rate * (landing(at, down.after) - landing(at, down.before));
            const auto twist = (right == low ? 1.0F : -1.0F) * down.rate * (slope(down.after) - slope(down.before));
            return std::array{node, node + beside, node + below, node + beside + below + twist};
        };
        const auto [first, second, third, fourth] = std::array{corner(0UZ, 0UZ), corner(1UZ, 0UZ), corner(0UZ, 1UZ), corner(1UZ, 1UZ)};
        return {
            .controls =
                std::array{first[0], first[1], second[1], second[0], first[2], first[3], second[3], second[2], third[2], third[3], fourth[3], fourth[2], third[0], third[1], fourth[1], fourth[0]}
        };
    }

    auto bounds() const -> simd_float4 {
        const auto held = [&](auto either) { return std::ranges::fold_left(controls, controls.front(), either); };
        const auto low = held([](simd_float2 least, simd_float2 next) static { return simd_min(least, next); });
        const auto high = held([](simd_float2 most, simd_float2 next) static { return simd_max(most, next); });
        return folds() ? simd_make_float4(high, low) : simd_make_float4(low, high);
    }

    auto moved(simd_float2 corner, simd_float2 last) const -> simd_float2 {
        return std::ranges::fold_left(std::views::indices(controls.size()), simd_make_float2(0.0F, 0.0F), [&](simd_float2 held, std::size_t index) {
            const auto row = index / side;
            const auto rest = corner + simd_make_float2(static_cast<float>(index % side), static_cast<float>(row)) / static_cast<float>(side - 1UZ);
            return simd_max(held, simd_abs(controls[index] - rest / last));
        });
    }

private:
    auto folds() const -> bool {
        constexpr std::array twice{1.0F, 2.0F, 1.0F};
        constexpr std::array thrice{1.0F, 3.0F, 3.0F, 1.0F};
        constexpr auto pairs = 144UZ;
        const auto areas = std::ranges::fold_left(std::views::indices(pairs), std::array<float, 36>{}, [&](std::array<float, 36> held, std::size_t pair) {
            const auto [column, row, along, line] = std::array{pair % 3UZ, pair / 3UZ % 4UZ, pair / 12UZ % 4UZ, pair / 48UZ};
            const auto across = controls[side * row + column + 1UZ] - controls[side * row + column];
            const auto down = controls[side * line + along + side] - controls[side * line + along];
            held[6UZ * (row + line) + column + along] += twice[column] * thrice[along] * thrice[row] * twice[line] * (across.x * down.y - across.y * down.x);
            return held;
        });
        return !std::ranges::all_of(areas, [](float area) static { return area > 0.0F; }) && !std::ranges::all_of(areas, [](float area) static { return area < 0.0F; });
    }
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

extern "C" auto imaging_warp_mesh_plane(const imaging_warp_mesh* mesh, simd_float4* plane) noexcept -> packed_float2 {
    const auto columns = std::size_t{mesh->columns};
    const auto rows = std::size_t{mesh->rows};
    const auto last = simd_make_float2(static_cast<float>(columns - 1UZ), static_cast<float>(rows - 1UZ));
    const auto texels = data::outcomes::borrowed(plane, columns * (2UZ * rows - 1UZ));
    const auto cells = std::views::indices(columns * (rows - 1UZ)) | std::views::transform([&](std::size_t index) {
        const auto column = index % columns;
        const auto row = index / columns;
        const auto patched = [&] {
            const auto patch = Patch::of(*mesh, column, row);
            return Cell{.bounds = patch.bounds(), .moved = patch.moved(simd_make_float2(static_cast<float>(column), static_cast<float>(row)), last)};
        };
        return column + 1UZ < columns ? patched() : Cell{};
    }) | std::ranges::to<std::vector>();
    std::ranges::copy(Patch::nodes_of(*mesh), texels.begin());
    std::ranges::transform(cells, texels.subspan(columns * rows).begin(), &Cell::bounds);
    const auto farthest = std::ranges::fold_left(cells, simd_make_float2(0.0F, 0.0F), [](simd_float2 held, const Cell& cell) static { return simd_max(held, cell.moved); });
    return {farthest.x, farthest.y};
}
