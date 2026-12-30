#include "meshes.h"

#include <algorithm>
#include <array>
#include <cstddef>
#include <mdspan>
#include <ranges>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/vectors.h"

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
    static constexpr auto side = 4UZ;

    std::array<simd_float2, side * side> controls;

    static auto of(std::mdspan<const simd_float4, std::dextents<std::size_t, 2>> nodes, std::size_t column, std::size_t row) -> Patch {
        const auto landing = [&](std::size_t across, std::size_t down) { return simd_make_float2(nodes[down, across]); };
        const auto corner = [&](std::size_t right, std::size_t low) {
            const auto at = column + right;
            const auto line = row + low;
            const auto across = Neighbors::of(at, nodes.extent(1UZ));
            const auto down = Neighbors::of(line, nodes.extent(0UZ));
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
        const auto box = std::ranges::fold_left(controls, simd_make_float4(controls.front(), controls.front()), [](simd_float4 held, simd_float2 point) static {
            return simd_make_float4(simd_min(held.xy, point), simd_max(held.zw, point));
        });
        return folds() ? box.zwxy : box;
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
        constexpr auto extent = twice.size() + thrice.size() - 1UZ;
        std::array<float, extent * extent> areas{};
        std::ranges::for_each(std::views::indices(twice.size() * side), [&](std::size_t vertical) {
            const auto along = vertical % side;
            const auto line = vertical / side;
            const auto down = controls[vertical + side] - controls[vertical];
            std::ranges::for_each(std::views::indices(twice.size() * side), [&](std::size_t horizontal) {
                const auto column = horizontal % twice.size();
                const auto row = horizontal / twice.size();
                const auto across = controls[side * row + column + 1UZ] - controls[side * row + column];
                areas[extent * (row + line) + column + along] += twice[column] * thrice[along] * thrice[row] * twice[line] * (across.x * down.y - across.y * down.x);
            });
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
    const std::mdspan nodes{texels.data(), rows, columns};
    std::ranges::copy(data::outcomes::borrowed(mesh->nodes, nodes.size()), texels.begin());
    const auto bounds = texels.subspan(nodes.size());
    simd_float2 farthest{};
    std::ranges::for_each(std::views::indices(rows - 1UZ), [&](std::size_t row) {
        const auto line = bounds.subspan(row * columns, columns);
        line.back() = simd_float4{};
        std::ranges::for_each(std::views::indices(columns - 1UZ), [&](std::size_t column) {
            const auto patch = Patch::of(nodes, column, row);
            line[column] = patch.bounds();
            farthest = simd_max(farthest, patch.moved(simd_make_float2(static_cast<float>(column), static_cast<float>(row)), last));
        });
    });
    return {farthest.x, farthest.y};
}
