#include <algorithm>
#include <cstddef>
#include <iterator>
#include <ranges>
#include <vector>

#include <catch2/catch_test_macros.hpp>

#include "graphics/materials/baking/formings.hxx"
#include "graphics/materials/loss.h"

using graphics::materials::Forming_step;
using graphics::materials::Forming_work;
using graphics::materials::plan_formings;
using graphics::materials::Stage_inputs;

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("a polish is shown alone beside a join of a broad tone, and not where something else reads the stone before it", "[materials]") {
    const std::vector<Stage_inputs> toned{{}, {.before = 1U, .loss = material_loss_worn}, {}, {.before = 2U, .second = 3U, .spanned = 0.02F}};
    const std::vector<Stage_inputs> patched{{}, {.before = 1U, .loss = material_loss_worn}, {.before = 2U, .second = 1U}};
    const std::vector<Stage_inputs> read{{}, {.before = 1U, .loss = material_loss_worn}, {.before = 2U, .named = {1U}}};
    CHECK(plan_formings(toned, toned.size()).shown == 2U);
    CHECK(plan_formings(patched, patched.size()).shown == 0U);
    CHECK(plan_formings(read, read.size()).shown == 0U);
}

TEST_CASE("an event reads the height every texel stands at, also where the one before it took nothing", "[materials]") {
    const std::vector<Stage_inputs> painted{{}, {.before = 1U, .loss = material_loss_worn}, {.before = 2U}, {.before = 3U, .loss = material_loss_worn}};
    const auto plan = plan_formings(painted, painted.size());
    CHECK(std::ranges::none_of(plan.steps, [](const Forming_step& step) static { return step.work == Forming_work::stage && step.worn != 0U && step.kept != 0U; }));
}

TEST_CASE("a break is found on what a storm bared, at the width of a join as at that of a texel", "[materials]") {
    constexpr std::size_t crack = 2U;
    const std::vector<Stage_inputs> wall{
        {}, {.before = 1U, .loss = material_loss_worn, .meets = false}, {.before = 2U, .loss = material_loss_broken}, {}, {.before = 3U, .second = 4U, .spanned = 0.02F}
    };
    const auto plan = plan_formings(wall, wall.size());
    auto found = plan.steps | std::views::filter([](const Forming_step& step) static { return step.work == Forming_work::loss && step.node == crack; });
    CHECK(std::ranges::distance(found) == 2);
    CHECK(std::ranges::all_of(found, [&](const Forming_step& step) { return std::ranges::find(plan.steps, step.before, &Forming_step::after)->worn == 1U; }));
}
