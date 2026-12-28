#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <memory>
#include <numbers>
#include <ranges>
#include <span>
#include <string_view>
#include <vector>

#include "../library.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/simulation/growth/reaction.h"

namespace {

using Catch::Matchers::WithinRel;
using test::metal::checked;
using test::simulation::done;
using test::simulation::Library;
using test::simulation::made;
using test::simulation::World;

// --- [FIXTURES] ------------------------------------------------------------------------

auto maze(float spacing) -> simulation_reaction_step {
    simulation_reaction_step frame{.domain = {.size = {.x = 1, .y = 1, .z = 0.01F}, .lower = {}, .upper = {}}, .cells = {256, 256, 1}, .parameters = simulation_reaction_parameters_maze};
    frame.parameters.spacing = spacing;
    return frame;
}

auto legs(const simulation_reaction_step& frame) -> std::vector<simulation_reaction_leg> {
    const scheduling_request request{.width = 0, .height = 0, .kept = 1U << simulation_reaction_role_state, .held = 0, .wanted = 0};
    std::vector<std::max_align_t> storage((simulation_reaction_plan(&frame, &request, nullptr, 0, nullptr) / sizeof(std::max_align_t)) + 1U);
    REQUIRE(simulation_reaction_plan(&frame, &request, storage.data(), storage.size() * sizeof(std::max_align_t), nullptr) > 0U);
    scheduling_plan plan{};
    std::memcpy(&plan, storage.data(), sizeof(plan));
#pragma clang unsafe_buffer_usage begin
    const std::span passes{plan.passes, plan.pass_count};
    const auto leg = [](const scheduling_pass& pass) static {
        const std::span arguments{pass.arguments, pass.argument_count};
        const auto record = std::ranges::find(arguments, scheduling_argument_kind_record, &scheduling_argument::kind);
        simulation_reaction_leg held{};
        std::memcpy(&held, record->bytes, sizeof(held));
        return held;
    };
#pragma clang unsafe_buffer_usage end
    return passes
           | std::views::filter([](const scheduling_pass& pass) static { return std::string_view{pass.function} == "simulation_reaction_advance"; })
           | std::views::transform(leg)
           | std::ranges::to<std::vector>();
}

struct Sheet {
    static constexpr auto side = 0.6F;
    static constexpr auto cells = 60UZ;

    World world;
    std::unique_ptr<simulation_reaction, std::constant_wrapper<simulation_reaction_destroy>> held;

    Sheet(const Library& library, simulation_reaction_parameters parameters, float cell, std::predicate<std::size_t, std::size_t> auto starts)
        : world{library, {.frame = 1.0 / 24.0, .history = 0U}}, held{made<simulation_reaction, simulation_reaction_destroy>([&](auto value, auto error) {
              const auto start =
                  std::views::indices(cells * cells) | std::views::transform([&](std::size_t place) { return starts(place % cells, place / cells) ? 1.0F : 0.0F; }) | std::ranges::to<std::vector>();
              const auto raised = checked(library.gpu.texture(MTLSizeMake(cells, cells, 1U), MTLPixelFormatR32Float, MTLTextureUsageShaderRead, std::as_bytes(std::span{start}), {.volume = true}));
              const simulation_domain domain{.size = {.x = side, .y = side, .z = 0.001F}, .lower = {}, .upper = {}};
              const simulation_reaction_scene scene{.parameters = parameters, .raised = raised};
              return simulation_reaction_create(world.held.get(), &domain, cell, &scene, value, error);
          })} {}

    auto at(const Library& library, double time) const -> std::vector<std::array<float, 4>> {
        world.reach(time);
        const auto shown = world.frame();
        field_picture grown{};
        done([&](void** error) { return simulation_reaction_field_read(held.get(), shown.get(), simulation_reaction_quantity_amount, &grown, error); });
        return library.read((__bridge id<MTLTexture>)grown.picture.texture);
    }
};

constexpr auto middle = [](std::size_t across, std::size_t down) static { return across == Sheet::cells / 2U && down == Sheet::cells / 2U; };
constexpr auto ragged_edge = [](std::size_t across, std::size_t down) static { return across <= down % 3U; };

struct Crossings {
    double across;
    double down;
};

auto crossings(std::span<const std::array<float, 4>> held) -> Crossings {
    const auto cells = static_cast<std::size_t>(std::lround(std::sqrt(static_cast<double>(held.size()))));
    const auto mean = std::ranges::fold_left(held, 0.0, [](double sum, const auto& lanes) static { return sum + double{lanes[0]}; }) / static_cast<double>(held.size());
    const auto counted = [&](std::size_t step) {
        const auto changes = [&](std::size_t cell) { return (step == 1U ? (cell + 1U) % cells != 0U : cell + cells < held.size()) && (held[cell][0] > mean) != (held[cell + step][0] > mean); };
        return static_cast<double>(std::ranges::count_if(std::views::indices(held.size()), changes)) / (static_cast<double>(cells) * double{Sheet::side});
    };
    return {.across = counted(1U), .down = counted(cells)};
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A second of growth is the same at any frame rate", "[growth]") {
    const auto rate = GENERATE(24U, 30U, 60U, 120U);
    auto frame = maze(0.08F);
    const auto grown = [&](std::uint32_t frames) {
        frame.interval = 1.0F / static_cast<float>(frames);
        return std::ranges::fold_left(std::views::indices(frames), 0.0, [&](double held, std::uint32_t number) {
            frame.time = static_cast<float>(number + 1U) / static_cast<float>(frames);
            return std::ranges::fold_left(legs(frame), held, [](double sum, const simulation_reaction_leg& leg) static { return sum + (double{leg.interval} * leg.steps); });
        });
    };
    CAPTURE(rate);
    CHECK_THAT(grown(rate), WithinRel(grown(1U), 1e-4));
}

TEST_CASE("A spacing too fine for the cells is refused by name", "[growth]") {
    const auto frame = maze(0.01F);
    const scheduling_request request{};
    scheduling_refusal refusal{};
    CHECK(simulation_reaction_plan(&frame, &request, nullptr, 0, &refusal) == 0U);
    CHECK(std::string_view{refusal.control} == "parameters.spacing");
    CHECK(refusal.least > 0.01);
}

TEST_CASE_METHOD(Library, "A maze stands at the spacing it states, on coarse cells and on fine ones", "[native][gpu][growth]") {
    const auto cell = GENERATE(0.005F, 0.0025F);
    const Sheet sheet{*this, simulation_reaction_parameters_maze, cell, middle};
    const auto [across, down] = crossings(sheet.at(*this, 16.0));
    CAPTURE(cell, across, down);
    CHECK_THAT(4.0 / (std::numbers::pi * (across + down) / 2.0), WithinRel(double{simulation_reaction_parameters_maze.spacing}, 0.15));
}

TEST_CASE_METHOD(Library, "Stripes run along their grain", "[native][gpu][growth]") {
    const Sheet sheet{*this, simulation_reaction_parameters_stripes, 0.005F, middle};
    const auto [across, down] = crossings(sheet.at(*this, 16.0));
    CAPTURE(across, down);
    CHECK(down > 4.0 * across);
}

TEST_CASE_METHOD(Library, "The front tells when it came and how far it had gone", "[native][gpu][growth]") {
    const Sheet sheet{*this, simulation_reaction_parameters_maze, 0.005F, ragged_edge};
    const auto held = sheet.at(*this, 10.0);
    const auto cells = static_cast<std::size_t>(std::lround(std::sqrt(static_cast<double>(held.size()))));
    const auto mean = [&](std::size_t column, std::size_t lane) {
        return std::ranges::fold_left(std::views::indices(cells), 0.0, [&](double sum, std::size_t row) { return sum + double{held[(row * cells) + column][lane]}; }) / static_cast<double>(cells);
    };
    const auto near = cells / 4U;
    const auto far = cells * 5U / 8U;
    const auto way = double{Sheet::side} * static_cast<double>(far - near) / static_cast<double>(cells);
    CHECK_THAT(mean(far, 3U) - mean(near, 3U), WithinRel(way, 0.12));
    CHECK_THAT(way / (mean(far, 2U) - mean(near, 2U)), WithinRel(double{simulation_reaction_parameters_maze.speed}, 0.15));
    CHECK(held.back()[3] < 0.0F);
}

}
