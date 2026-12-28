#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators_range.hpp>

#include <algorithm>
#include <cstddef>
#include <random>
#include <ranges>
#include <vector>

#include "graphics/materials/baking/formings.hpp"
#include "graphics/materials/loss.h"

namespace {

using graphics::materials::Forming_plan;
using graphics::materials::Forming_step;
using graphics::materials::Forming_work;
using graphics::materials::plan_formings;
using graphics::materials::Stage_inputs;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto drawn_chain(std::size_t seed) -> std::vector<Stage_inputs> {
    std::mt19937_64 draws{seed};
    const auto below = [&](std::size_t count) { return std::uniform_int_distribution<std::size_t>{0U, count - 1U}(draws); };
    std::vector<Stage_inputs> stages{};
    std::ranges::for_each(std::views::indices(1U + below(8U)), [&](std::size_t index) {
        const auto loss = static_cast<Material_loss>(below(3U));
        const bool forms = loss == material_loss_none;
        const auto before = below(4U) == 0U ? below(index + 1U) : index;
        const auto named = below(index + 1U);
        stages.push_back(
            {.before = before,
                .second = forms && index > 0U && below(3U) == 0U ? 1U + below(index) : 0U,
                .loss = loss,
                .meets = forms || below(3U) != 0U,
                .spanned = forms ? 0.01F * static_cast<float>(below(3U)) : 0.0F,
                .named = named != before && below(3U) == 0U ? std::vector{named} : std::vector<std::size_t>{}});
    });
    return stages;
}

auto astray(const Forming_plan& plan) -> std::ptrdiff_t {
    std::vector<std::size_t> lying(plan.states);
    std::vector<bool> kept(plan.depths + 1U);
    return std::ranges::count_if(plan.steps, [&](const Forming_step& step) {
        const auto lies = [&](std::size_t value) { return value == 0U || lying[plan.slots[value]] == value; };
        const bool found = std::ranges::all_of(step.held(), lies) && std::ranges::all_of(step.named, lies);
        const bool read = (step.top == 0U || kept[step.top]) && (step.base == 0U || kept[step.base]);
        const bool written = step.kept != 0U && kept[step.kept];
        std::ranges::for_each(std::views::repeat(step.after, step.after != 0U ? 1 : 0), [&](std::size_t value) { lying[plan.slots[value]] = value; });
        kept[step.kept] = step.kept != 0U;
        return !found || !read || written;
    });
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("a coat is formed once, on the ground a chip and a storm left it", "[materials]") {
    constexpr std::size_t storm = 3U;
    constexpr std::size_t paint = 4U;
    const std::vector<Stage_inputs> wall{
        {.before = 0U}, {.before = 1U}, {.before = 2U, .loss = material_loss_worn}, {.before = 3U, .loss = material_loss_worn, .meets = false}, {.before = 4U, .spanned = 0.005F}
    };
    const auto plan = plan_formings(wall, wall.size());
    const auto lays = [](const Forming_step& step) static { return step.work == Forming_work::stage && step.node == paint; };
    REQUIRE(std::ranges::count_if(plan.steps, lays) == 1);
    const auto laid = std::ranges::find_if(plan.steps, lays);
    const auto shown = std::ranges::find(plan.steps, laid->before, &Forming_step::after);
    CHECK(shown->node == storm);
    CHECK(shown->worn != 0U);
    CHECK(laid->level != 0U);
}

TEST_CASE("a polish is shown alone beside a join of a broad tone, and not where something else reads the stone before it", "[materials]") {
    const std::vector<Stage_inputs> toned{{}, {.before = 1U, .loss = material_loss_worn}, {}, {.before = 2U, .second = 3U, .spanned = 0.02F}};
    const std::vector<Stage_inputs> patched{{}, {.before = 1U, .loss = material_loss_worn}, {.before = 2U, .second = 1U}};
    const std::vector<Stage_inputs> read{{}, {.before = 1U, .loss = material_loss_worn}, {.before = 2U, .named = {1U}}};
    CHECK(plan_formings(toned, toned.size()).shown == 2U);
    CHECK(plan_formings(patched, patched.size()).shown == 0U);
    CHECK(plan_formings(read, read.size()).shown == 0U);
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

TEST_CASE("each step finds the surfaces and the heights it reads where the plan keeps them, and none is written twice", "[materials]") {
    const auto stages = drawn_chain(GENERATE(range(0UZ, 512UZ)));
    std::ranges::for_each(std::views::indices(stages.size() + 1U), [&](std::size_t surface) {
        CAPTURE(surface);
        CHECK(astray(plan_formings(stages, surface)) == 0);
    });
}
