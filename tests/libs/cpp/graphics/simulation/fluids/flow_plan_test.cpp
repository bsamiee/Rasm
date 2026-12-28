#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <ranges>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/simulation/domain.h"
#include "graphics/simulation/fluids/flow.h"

namespace {

using data::outcomes::borrowed;

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto state = 1ULL << simulation_fluid_role_velocity
                       | 1ULL << simulation_fluid_role_pressure
                       | 1ULL << simulation_fluid_role_matter
                       | 1ULL << simulation_fluid_role_color
                       | 1ULL << simulation_fluid_role_age
                       | 1ULL << simulation_fluid_role_faces;
constexpr auto results = 1ULL << simulation_fluid_role_walls
                         | 1ULL << simulation_fluid_role_burning
                         | 1ULL << simulation_fluid_role_motion
                         | 1ULL << simulation_fluid_role_vorticity
                         | 1ULL << simulation_fluid_role_measures;

struct Form {
    std::uint32_t even;
    std::uint32_t steps;
    std::uint32_t parts;
    std::uint32_t depth;
    double interval;
};

struct Planned {
    simulation_fluid_source source{
        .shape = {.center = {.x = 0.32F, .y = 0.1F, .z = 0.32F}, .extent = {.x = 0.05F, .y = 0.05F, .z = 0.05F}},
        .matter = {.temperature = 600.0F, .smoke = 1e-3F, .color = {1.0F, 0.0F, 0.0F}},
        .rates = {.temperature = 50.0F, .smoke = 50.0F},
        .supply = simulation_supply_total,
        .active = {0.0F, std::numeric_limits<float>::infinity()}
    };
    simulation_body body{.shape = {.center = {.x = 0.32F, .y = 0.4F, .z = 0.32F}, .extent = {.x = 0.1F, .y = 0.05F, .z = 0.1F}}, .openness = 0.5F, .temperature = 400.0F, .warming = 5.0F};
    std::vector<std::max_align_t> room{};

    auto operator()(const Form& form, std::uint64_t kept) -> const scheduling_plan& {
        const simulation_fluid_scene scene{
            .fluid = {.gravity = {0.0F, -9.81F, 0.0F}, .buoyancy = 1.0F, .confinement = 2.0F, .sharpness = 1.0F},
            .air = {.temperature = 293.0F, .density = 1.2F, .oxygen = 0.232F},
            .tracked = 1U << simulation_quantity_age,
            .sources = {.first = &source, .count = 1U},
            .bodies = {.first = &body, .count = 1U}
        };
        const simulation_fluid_step step{
            .scene = &scene,
            .domain = {.size = {0.64F, 0.64F, 0.02F * static_cast<float>(form.depth)}},
            .cells = {32U, 32U, form.depth},
            .refinement = 2U,
            .steps = form.steps,
            .parts = form.parts,
            .cycles = 2U,
            .even = form.even,
            .time = 1.0,
            .interval = form.interval
        };
        const scheduling_request request{.kept = kept, .wanted = results};
        scheduling_refusal refusal{};
        const auto size = simulation_fluid_plan(&step, &request, nullptr, 0U, &refusal);
        CAPTURE(refusal.control, refusal.value, refusal.least, refusal.most, refusal.row);
        REQUIRE(size > 0U);
        room.resize(size / sizeof(std::max_align_t) + 1U);
        REQUIRE(simulation_fluid_plan(&step, &request, room.data(), size, &refusal) == size);
        return *static_cast<const scheduling_plan*>(static_cast<const void*>(room.data()));
    }
};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("a pass of a fluid reads only what an earlier pass or the last frame wrote", "[native][simulation]") {
    const auto form = GENERATE(Form{.even = 0U, .steps = 3U, .parts = 4U, .depth = 32U, .interval = 0.02},
        Form{.even = 1U, .steps = 2U, .parts = 1U, .depth = 1U, .interval = 0.02},
        Form{.even = 0U, .steps = 1U, .parts = 3U, .depth = 1U, .interval = 0.02},
        Form{.even = 0U, .steps = 1U, .parts = 1U, .depth = 32U, .interval = 0.0});
    const auto kept = GENERATE(as<std::uint64_t>{}, 0U, state);
    Planned planned{};
    const auto& plan = planned(form, kept);
    const auto resources = borrowed(plan.resources, plan.resource_count);
    std::vector<bool> filled(resources.size());
    std::ranges::transform(resources, filled.begin(), [](const scheduling_resource& resource) static { return resource.source == scheduling_source_previous || resource.zeroed != 0U; });
    std::ranges::for_each(borrowed(plan.passes, plan.pass_count), [&](const scheduling_pass& pass) {
        const auto touched = borrowed(pass.arguments, pass.argument_count) | std::views::filter([](const scheduling_argument& argument) static { return argument.resource != 0U; });
        const auto writes = [](const scheduling_argument& argument) static { return argument.access != scheduling_access_read; };
        CAPTURE(pass.function);
        std::ranges::for_each(touched | std::views::filter([&](const scheduling_argument& argument) { return !writes(argument); }), [&](const scheduling_argument& argument) {
            CAPTURE(argument.slot);
            CHECK(static_cast<bool>(filled[argument.resource - 1U]));
            CHECK(std::ranges::none_of(touched, [&](const scheduling_argument& other) { return writes(other) && other.resource == argument.resource; }));
        });
        std::ranges::for_each(touched | std::views::filter(writes), [&](const scheduling_argument& argument) { filled[argument.resource - 1U] = true; });
    });
    const auto left = [&](std::size_t place) { return resources[place].source == scheduling_source_next; };
    const auto lasting = std::views::indices(resources.size()) | std::views::filter(left) | std::ranges::to<std::vector>();
    CHECK(lasting.size() == 6U);
    CHECK(std::ranges::all_of(lasting, [&](std::size_t place) -> bool { return filled[place]; }));
}

}
