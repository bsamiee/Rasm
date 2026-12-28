#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <functional>
#include <numbers>
#include <ranges>
#include <string_view>
#include <vector>

#include "../library.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/simulation/growth/reaction.h"

namespace {

using Catch::Matchers::WithinRel;
using test::simulation::Library;
using test::simulation::made;
using test::simulation::World;

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto side = 0.6F;

struct Grown {
    std::vector<std::array<float, 4>> held;
    std::size_t cells;

    Grown(const Library& library, const simulation_reaction_parameters& parameters, float cell, double time, std::predicate<NSUInteger, NSUInteger> auto starts)
        : held{[&] {
              const World world{library, {.frame = 1.0 / 24.0, .history = 0U}};
              const simulation_domain sheet{.size = {.x = side, .y = side, .z = 0.001F}, .lower = {}, .upper = {}};
              const auto raised = library.filled(60U, 60U, [&](NSUInteger across, NSUInteger down) { return starts(across, down) ? 1.0F : 0.0F; }, {.volume = true});
              const simulation_reaction_scene scene{.parameters = parameters, .raised = raised};
              const auto reaction = made(simulation_reaction_create, simulation_reaction_destroy, world.held.get(), &sheet, cell, &scene);
              world.reach(time);
              return world.stored(simulation_reaction_field_read, reaction.get(), simulation_reaction_quantity_amount);
          }()},
          cells{static_cast<std::size_t>(std::lround(side / cell))} {}

    auto crossings(std::size_t step) const -> double {
        const auto mean = std::ranges::fold_left(held, 0.0, [](double sum, const auto& lanes) static { return sum + double{lanes[0]}; }) / static_cast<double>(held.size());
        const auto changes = [&](std::size_t cell) { return (step == 1U ? (cell + 1U) % cells != 0U : cell + cells < held.size()) && (held[cell][0] > mean) != (held[cell + step][0] > mean); };
        return static_cast<double>(std::ranges::count_if(std::views::indices(held.size()), changes)) / (static_cast<double>(cells) * double{side});
    }
};

constexpr auto middle = [](NSUInteger across, NSUInteger down) static { return across == 30U && down == 30U; };
constexpr auto ragged_edge = [](NSUInteger across, NSUInteger down) static { return across <= down % 3U; };

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A spacing too fine for the cells is refused with the least one they hold", "[growth]") {
    simulation_reaction_step frame{.domain = {.size = {.x = 1, .y = 1, .z = 0.01F}, .lower = {}, .upper = {}}, .cells = {256, 256, 1}, .parameters = simulation_reaction_parameters_maze};
    frame.parameters.spacing = 0.01F;
    const scheduling_request request{};
    scheduling_refusal refusal{};
    CHECK(simulation_reaction_plan(&frame, &request, nullptr, 0, &refusal) == 0U);
    CHECK(std::string_view{refusal.control} == "parameters.spacing");
    frame.parameters.spacing = static_cast<float>(refusal.least * 1.001);
    CHECK(simulation_reaction_plan(&frame, &request, nullptr, 0, nullptr) > 0U);
}

TEST_CASE_METHOD(Library, "A maze stands at the spacing it states, on coarse cells and on fine ones", "[native][gpu][growth]") {
    const auto cell = GENERATE(0.005F, 0.0025F);
    const Grown maze{*this, simulation_reaction_parameters_maze, cell, 16.0, middle};
    CAPTURE(cell);
    CHECK_THAT(8.0 / (std::numbers::pi * (maze.crossings(1U) + maze.crossings(maze.cells))), WithinRel(double{simulation_reaction_parameters_maze.spacing}, 0.15));
}

TEST_CASE_METHOD(Library, "Stripes run along their grain", "[native][gpu][growth]") {
    const Grown stripes{*this, simulation_reaction_parameters_stripes, 0.005F, 16.0, middle};
    CHECK(stripes.crossings(stripes.cells) > 4.0 * stripes.crossings(1U));
}

TEST_CASE_METHOD(Library, "The front tells when it came and how far it had gone", "[native][gpu][growth]") {
    const auto [texels, cells] = Grown{*this, simulation_reaction_parameters_maze, 0.005F, 10.0, ragged_edge};
    const auto mean = [&](std::size_t column, std::size_t lane) {
        return std::ranges::fold_left(std::views::indices(cells), 0.0, [&](double sum, std::size_t row) { return sum + double{texels[(row * cells) + column][lane]}; }) / static_cast<double>(cells);
    };
    const auto near = cells / 4U;
    const auto far = cells * 5U / 8U;
    const auto way = double{side} * static_cast<double>(far - near) / static_cast<double>(cells);
    CHECK_THAT(mean(far, 3U) - mean(near, 3U), WithinRel(way, 0.12));
    CHECK_THAT(way / (mean(far, 2U) - mean(near, 2U)), WithinRel(double{simulation_reaction_parameters_maze.speed}, 0.15));
    CHECK(texels.back()[3] < 0.0F);
}

}
