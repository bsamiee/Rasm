#include "meshes.h"

#include <algorithm>
#include <array>
#include <cstddef>
#include <ranges>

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

struct Patch {
    std::array<simd_float2, 16> controls;

    template <typename Field>
    static auto of(const Field& field, const Warp_mesh& mesh, std::size_t column, std::size_t row) -> Patch {
        const auto corner = [&](std::size_t right, std::size_t low) {
            const auto at = column + right;
            const auto line = row + low;
            const auto across = Neighbors::of(at, mesh.columns);
            const auto down = Neighbors::of(line, mesh.rows);
            const auto slope = [&](std::size_t along) { return across.rate * (field(across.after, along) - field(across.before, along)); };
            const auto node = field(at, line);
            const auto beside = (right == 0UZ ? 1.0F : -1.0F) * slope(line);
            const auto below = (low == 0UZ ? 1.0F : -1.0F) * down.rate * (field(at, down.after) - field(at, down.before));
            const auto twist = (right == low ? 1.0F : -1.0F) * down.rate * (slope(down.after) - slope(down.before));
            return std::array{node, node + beside, node + below, node + beside + below + twist};
        };
        const auto [a, b, c, d] = std::array{corner(0UZ, 0UZ), corner(1UZ, 0UZ), corner(0UZ, 1UZ), corner(1UZ, 1UZ)};
        return {.controls = std::array{a[0], a[1], b[1], b[0], a[2], a[3], b[3], b[2], c[2], c[3], d[3], d[2], c[0], c[1], d[1], d[0]}};
    }

    auto low() const -> simd_float2 {
        return std::ranges::fold_left(controls, controls.front(), [](simd_float2 held, simd_float2 next) static { return simd_min(held, next); });
    }

    auto high() const -> simd_float2 {
        return std::ranges::fold_left(controls, controls.front(), [](simd_float2 held, simd_float2 next) static { return simd_max(held, next); });
    }

    auto folds() const -> bool {
        constexpr std::array twice{1.0F, 2.0F, 1.0F};
        constexpr std::array thrice{1.0F, 3.0F, 3.0F, 1.0F};
        constexpr auto pairs = 144UZ;
        const auto areas = std::ranges::fold_left(std::views::indices(pairs), std::array<float, 36>{}, [&](std::array<float, 36> held, std::size_t pair) {
            const auto [i, j, k, l] = std::array{pair % 3UZ, pair / 3UZ % 4UZ, pair / 12UZ % 4UZ, pair / 48UZ};
            const auto across = controls[4UZ * j + i + 1UZ] - controls[4UZ * j + i];
            const auto down = controls[4UZ * l + k + 4UZ] - controls[4UZ * l + k];
            held[6UZ * (j + l) + i + k] += twice[i] * thrice[k] * thrice[j] * twice[l] * (across.x * down.y - across.y * down.x);
            return held;
        });
        return !std::ranges::all_of(areas, [](float area) static { return area > 0.0F; }) && !std::ranges::all_of(areas, [](float area) static { return area < 0.0F; });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto nodes_of(const Warp_mesh& mesh) { return std::views::counted(mesh.nodes, static_cast<std::ptrdiff_t>(std::size_t{mesh.columns} * mesh.rows)); }

auto landings(const Warp_mesh& mesh) {
    return [nodes = nodes_of(mesh), columns = std::size_t{mesh.columns}](
               std::size_t column, std::size_t row) { return simd_make_float2(nodes[row * columns + column].x, nodes[row * columns + column].y); };
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_warp_mesh_plane(const Warp_mesh* mesh, simd_float4* plane) noexcept -> void {
    const auto field = landings(*mesh);
    const auto columns = std::size_t{mesh->columns};
    const auto rows = std::size_t{mesh->rows};
    const auto texels = std::views::counted(plane, static_cast<std::ptrdiff_t>(columns * (2UZ * rows - 1UZ)));
    std::ranges::copy(nodes_of(*mesh), texels.begin());
    std::ranges::transform(std::views::indices(columns * (rows - 1UZ)), texels.begin() + static_cast<std::ptrdiff_t>(columns * rows), [&](std::size_t index) -> simd_float4 {
        const auto column = index % columns;
        const auto bounded = [&] -> simd_float4 {
            const auto patch = Patch::of(field, *mesh, column, index / columns);
            const auto [low, high] = std::array{patch.low(), patch.high()};
            return patch.folds() ? simd_float4{high.x, high.y, low.x, low.y} : simd_float4{low.x, low.y, high.x, high.y};
        };
        return column + 1UZ < columns ? bounded() : simd_float4{};
    });
}

extern "C" auto imaging_warp_mesh_farthest(const Warp_mesh* mesh) noexcept -> packed_float2 {
    const auto columns = std::size_t{mesh->columns};
    const auto last = simd_make_float2(static_cast<float>(mesh->columns - 1U), static_cast<float>(mesh->rows - 1U));
    const auto moved = [&, field = landings(*mesh)](std::size_t column, std::size_t row) { return field(column, row) - simd_make_float2(static_cast<float>(column), static_cast<float>(row)) / last; };
    auto cells = std::views::indices(columns * (mesh->rows - 1UZ)) | std::views::filter([columns](std::size_t index) { return index % columns + 1UZ < columns; });
    const auto farthest = std::ranges::fold_left(cells, simd_make_float2(0.0F, 0.0F), [&](simd_float2 held, std::size_t index) {
        const auto patch = Patch::of(moved, *mesh, index % columns, index / columns);
        return simd_max(held, simd_max(patch.high(), -patch.low()));
    });
    return {farthest.x, farthest.y};
}
