#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/materials/interface.h"
#include "graphics/materials/layouts/drawn.h"
#include "graphics/materials/layouts/unit_list.h"
#include "graphics/shading/fields/paths.h"
#include "graphics/vector/paths.h"
#include "materials/library.hpp"
#include "metal/compute_harness.hpp"
#include "testing/tolerance.hpp"

namespace material {

namespace {

using test::Tolerance;
using test::material::Library;
using test::material::Region;
using test::metal::checked;

// --- [TYPES] ---------------------------------------------------------------------------

struct Brick {
    simd_double2 low;
    simd_double2 high;

    auto distance(simd_double2 at) const -> double {
        const auto beyond = simd_max(low - at, at - high);
        return simd_length(simd_max(beyond, simd_double2{0, 0})) + std::min(simd_reduce_max(beyond), 0.0);
    }

    auto corners() const -> std::array<packed_float2, 4> {
        const auto place = [](double x, double y) static { return packed_float2{static_cast<float>(x), static_cast<float>(y)}; };
        return {place(low.x, low.y), place(high.x, low.y), place(high.x, high.y), place(low.x, high.y)};
    }
};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("bricks drawn as paths bake into units with exact distances, lots and sides of their own, over the border of a tile too", "[native][gpu][materials]") {
    constexpr Region tile{
        .texel = 0x1p-8F,
        .width = 64U,
        .height = 32U,
        .tiles = true,
        .row_mask = material_stored_rows(material_property_edge_distance, material_property_element, material_property_lot, material_property_moisture)
    };
    constexpr double joint = 0.01;
    const auto brick = [](double x, double course) static {
        return Brick{.low = {x - 0.0625 + 0.5 * joint, -0.0625 * (course + 1) + 0.5 * joint}, .high = {x + 0.0625 - 0.5 * joint, -0.0625 * course - 0.5 * joint}};
    };
    const std::array bricks{brick(0.0625, 0), brick(0.1875, 0), brick(0.125, 1), brick(0.25, 1)};
    constexpr std::array verbs{vector_verb_move, vector_verb_line, vector_verb_line, vector_verb_line, vector_verb_close};
    const auto drawn = std::views::repeat(verbs, std::ssize(bricks)) | std::views::join | std::ranges::to<std::vector>();
    const auto points = bricks | std::views::transform(&Brick::corners) | std::views::join | std::ranges::to<std::vector>();
    const std::vector<vector_path> each(bricks.size(), vector_path{.verb_count = verbs.size()});
    const vector_paths paths{.paths = each.data(), .path_count = each.size(), .verbs = drawn.data(), .verb_count = drawn.size(), .points = points.data(), .point_count = points.size()};
    std::vector<vector_area> areas(bricks.size());
    std::vector<std::uint32_t> tree(vector_paths_areas(&paths, vector_fill_rule_nonzero, 0, areas.data(), nullptr, 0U, nullptr) / sizeof(std::uint32_t));
    REQUIRE(vector_paths_areas(&paths, vector_fill_rule_nonzero, 0, nullptr, tree.data(), tree.size() * sizeof(std::uint32_t), nullptr) == tree.size() * sizeof(std::uint32_t));
    const auto units = std::views::enumerate(areas) | std::views::transform([](const auto& row) static {
        const auto& [index, area] = row;
        const auto number = static_cast<std::uint32_t>(index);
        return material_set_unit{.middle = area.middle, .along = {number % 2U == 0U ? 1.0F : -1.0F, 0.0F}, .size = area.size, .element = number + 11U, .lot = number + 5U};
    }) | std::ranges::to<std::vector>();
    const material_drawing drawing{.tree = reinterpret_cast<const field_tree*>(tree.data()), .units = units.data(), .unit_count = units.size()};
    const material_outline outline{.drawing = &drawing};
    const auto library = checked(Library::open());
    const auto program = checked(library.program(std::array{test::material::Node{
        .stage = "material_adjustment",
        .text =
            R"({"stage": "material_adjustment", "property": "moisture", "operation": "over", "value": [1, 0, 0, 0], "share": {"field": {"stage": "material_piece_side", "direction": 1.5707964}, "lane": "y"}})"
    }}));
    const auto baked = checked(test::material::bake(*program, tile, {.passes = {.outline = &outline}}));
    std::ranges::for_each(std::views::indices(std::size_t{tile.width} * tile.height), [&](std::size_t pixel) {
        const auto x = pixel % tile.width;
        const auto y = pixel / tile.width;
        const simd_double2 at{(static_cast<double>(x) + 0.5) * double{tile.texel}, -(static_cast<double>(y) + 0.5) * double{tile.texel}};
        const auto nearest = [&](const Brick& own) {
            return std::ranges::min(std::views::indices(9) | std::views::transform([&](int copy) { return own.distance(at + simd_double2{0.25 * (copy % 3 - 1), 0.125 * (copy / 3 - 1)}); }));
        };
        const auto distances = bricks | std::views::transform(nearest) | std::ranges::to<std::vector>();
        const auto closest = std::ranges::min_element(distances);
        const auto low = static_cast<std::uint32_t>(baked.at(material_property_element, x, y));
        const auto expected = *closest <= 0 ? static_cast<std::uint32_t>(closest - distances.begin()) + 11U : 0U;
        CAPTURE(x, y, *closest);
        CHECK(Tolerance{.absolute = 1e-6}(double{baked.at(material_property_edge_distance, x, y)}, *closest));
        CHECK(low == expected);
        std::ranges::for_each(std::views::indices(bricks.size()) | std::views::filter([&](std::size_t index) { return distances[index] <= 0; }), [&](std::size_t index) {
            const auto& [bottom, top] = bricks[index];
            const auto risen = std::fmod(at.y - bottom.y + 0.125, 0.125) / (top.y - bottom.y);
            CHECK(static_cast<std::uint32_t>(baked.at(material_property_lot, x, y)) == units[index].lot);
            CHECK(Tolerance{.absolute = 1e-5}(double{baked.at(material_property_moisture, x, y)}, index % 2U == 0U ? 1.0 - risen : risen));
        });
    });
    std::ranges::for_each(std::views::zip(bricks, areas), [](const auto& pair) static {
        const auto& [own, area] = pair;
        const auto extent = own.high - own.low;
        const Tolerance close{.absolute = 1e-6};
        CHECK((close(double{area.size.x}, extent.x) && close(double{area.size.y}, extent.y) && close(double{area.covered}, extent.x * extent.y)));
    });
}

}

}
