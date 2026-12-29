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
#include "materials/library.hxx"
#include "metal/compute_harness.hxx"
#include "testing/tolerance.hxx"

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
    constexpr float pitch = 0x1p-8F;
    static constexpr Region tile{
        .texel = pitch,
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
    REQUIRE(vector_paths_areas(&paths, vector_fill_rule_nonzero, 0, areas.data(), nullptr, 0U, nullptr) > 0U);
    const auto units = std::views::enumerate(areas) | std::views::transform([](const auto& row) static {
        const auto& [index, area] = row;
        const auto number = static_cast<std::uint32_t>(index);
        return material_set_unit{.middle = area.middle, .along = {number % 2U == 0U ? 1.0F : -1.0F, 0.0F}, .size = area.size, .element = number + 11U, .lot = number + 5U};
    }) | std::ranges::to<std::vector>();
    const material_drawing drawing{.paths = &paths, .units = units.data(), .rule = vector_fill_rule_nonzero};
    const material_outline outline{.drawing = &drawing};
    const auto library = checked(Library::open());
    const auto program = checked(library.compile(R"({"formed": [
        {"stage": "material_adjustment", "property": "moisture", "operation": "over", "value": [1, 0, 0, 0],
         "share": {"field": {"stage": "material_piece_side", "direction": 1.5707964}, "lane": "y"}}
    ]})"));
    const auto baked = checked(library.bake(*program, tile, {.passes = {.outline = &outline}}));
    constexpr double width = double{pitch} * tile.width;
    constexpr double height = double{pitch} * tile.height;
    constexpr std::array shifts{-1.0, 0.0, 1.0};
    const auto offsets = std::views::indices(shifts.size() * shifts.size())
                         | std::views::transform([&](std::size_t index) { return simd_double2{width * shifts[index % shifts.size()], height * shifts[index / shifts.size()]}; });
    std::ranges::for_each(std::views::indices(std::size_t{tile.width} * tile.height), [&](std::size_t pixel) {
        const auto x = pixel % tile.width;
        const auto y = pixel / tile.width;
        const simd_double2 at{(static_cast<double>(x) + 0.5) * double{pitch}, -(static_cast<double>(y) + 0.5) * double{pitch}};
        const auto nearest = [&](const Brick& own) { return std::ranges::min(offsets | std::views::transform([&](simd_double2 offset) { return own.distance(at + offset); })); };
        std::array<double, bricks.size()> distances{};
        std::ranges::transform(bricks, distances.begin(), nearest);
        const auto closest = std::ranges::min_element(distances);
        const auto low = static_cast<std::uint32_t>(baked.at(material_property_element, pixel));
        const auto expected = *closest <= 0 ? static_cast<std::uint32_t>(closest - distances.begin()) + 11U : 0U;
        CAPTURE(x, y, *closest);
        CHECK(Tolerance{.absolute = 1e-6}(double{baked.at(material_property_edge_distance, pixel)}, *closest));
        CHECK(low == expected);
        std::ranges::for_each(std::views::indices(bricks.size()) | std::views::filter([&](std::size_t index) { return distances[index] <= 0; }), [&](std::size_t index) {
            const auto& [bottom, top] = bricks[index];
            const auto risen = std::fmod(at.y - bottom.y + height, height) / (top.y - bottom.y);
            CHECK(static_cast<std::uint32_t>(baked.at(material_property_lot, pixel)) == units[index].lot);
            CHECK(Tolerance{.absolute = 1e-5}(double{baked.at(material_property_moisture, pixel)}, index % 2U == 0U ? 1.0 - risen : risen));
        });
    });
}

}

}
