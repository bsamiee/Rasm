#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <numeric>
#include <ranges>
#include <span>
#include <string_view>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/simulation/growth/reaction.h"

namespace graphics::simulation {

using Catch::Matchers::WithinRel;

// --- [FIXTURES] ------------------------------------------------------------------------

auto maze(float spacing) -> simulation_reaction_step {
    return {
        .domain = {.size = {.x = 1, .y = 1, .z = 0.01F}, .lower = {}, .upper = {}},
        .cells = {256, 256, 1},
        .parameters =
            {.model = simulation_reaction_model_gray_scott, .spacing = spacing, .speed = 0.05F, .rates = {0.033F, 0.0588F}, .ratio = 0.35F, .grain = {0, 0}, .stretch = 1, .height = 0, .period = 0},
        .time = 0,
        .interval = 0,
        .begins = 0U
    };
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

}
