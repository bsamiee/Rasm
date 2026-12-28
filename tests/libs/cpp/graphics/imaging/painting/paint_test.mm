#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <functional>
#include <limits>
#include <ranges>
#include <span>
#include <string_view>
#include <vector>

extern "C" {
#include "graphics/imaging/painting/paint.h"
#include "graphics/scheduling/plan.h"
#include "graphics/shading/surfaces/substances.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

struct Stated {
    std::vector<std::byte> storage;

    static auto of(imaging_paint_work work, std::span<const imaging_paint_step> steps, const scheduling_request& request) -> Stated {
        work.steps = steps.data();
        work.step_count = static_cast<std::uint32_t>(steps.size());
        Stated plan{.storage = std::vector<std::byte>(imaging_paint_plan(&work, &request, nullptr, 0U, nullptr))};
        REQUIRE(!plan.storage.empty());
        REQUIRE(imaging_paint_plan(&work, &request, plan.storage.data(), plan.storage.size(), nullptr) == plan.storage.size());
        return plan;
    }

#pragma clang unsafe_buffer_usage begin

    auto plan() const -> const scheduling_plan& { return *static_cast<const scheduling_plan*>(__builtin_assume_aligned(storage.data(), alignof(scheduling_plan))); }

    auto passes(std::string_view function) const -> std::vector<scheduling_pass> {
        return std::span{plan().passes, plan().pass_count}
               | std::views::filter([function](const scheduling_pass& pass) { return std::string_view{pass.function} == function; })
               | std::ranges::to<std::vector>();
    }

    auto rounds() const -> std::vector<imaging_paint_round> {
        return passes("imaging_paint_run") | std::views::transform([](const scheduling_pass& pass) static {
            const std::span arguments{pass.arguments, pass.argument_count};
            const auto record = std::ranges::find(arguments, sizeof(imaging_paint_round), &scheduling_argument::size);
            REQUIRE(record != arguments.end());
            imaging_paint_round round{};
            std::memcpy(&round, record->bytes, sizeof(round));
            return round;
        }) | std::ranges::to<std::vector>();
    }

#pragma clang unsafe_buffer_usage end
};

auto studio(float pixel) -> imaging_paint_work {
    return {
        .palette = {.pigments = {{.body = pigment_ultramarine, .share = 0.45F, .grain = 4.0F, .density = 2350.0F, .staining = 0.15F}}, .count = 1U, .binder = 1.4F, .roughness = 0.9F},
        .sheet = {.color = {.x = 0.9F, .y = 0.9F, .z = 0.85F}, .pixel = pixel, .relief_size = {0.1F, 0.1F}, .tooth = 1.0F, .sizing = 1.0F},
        .water = {.viscosity = 1.0e-3F, .drying = 600.0F, .rim = 0.5F, .rim_width = 2.0e-4F}
    };
}

auto wash(float water, float seconds) -> imaging_paint_step { return {.kind = imaging_paint_step_kind_wash, .seconds = seconds, .wash = {.strength = 1.0F, .water = water, .ending = 0.25F}}; }

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A wash runs as far and as long at twice the pixels", "[painting]") {
    const auto runs = [](std::uint32_t side) {
        const std::array steps{wash(1.0e-4F, std::numeric_limits<float>::infinity())};
        return Stated::of(studio(0.2F / static_cast<float>(side)), steps, {.width = side, .height = side}).rounds();
    };
    const auto coarse = runs(1024U);
    const auto fine = runs(2048U);
    const auto farthest = [](const auto& rounds) static {
        return std::ranges::max(rounds | std::views::transform([](const imaging_paint_round& round) static { return round.cell * static_cast<float>(round.stride); }));
    };
    CHECK_THAT(farthest(fine), Catch::Matchers::WithinRel(farthest(coarse), 1e-5F));
    CHECK(fine.size() == coarse.size() + imaging_paint_limit_rounds);
    CHECK(std::ranges::equal(
        coarse, fine | std::views::take(coarse.size()), [](float a, float b) static { return std::abs(a - b) <= 1e-5F * a; }, &imaging_paint_round::seconds, &imaging_paint_round::seconds));
}

TEST_CASE("A wash left for a stated time keeps running for that time and stays wet", "[painting]") {
    const std::array steps{wash(1.0e-4F, 150.0F)};
    const auto rounds = Stated::of(studio(1.0e-4F), steps, {.width = 512U, .height = 512U}).rounds();
    const auto passed = std::ranges::fold_left(rounds | std::views::transform(&imaging_paint_round::seconds), 0.0F, std::plus{});
    const auto kept = std::ranges::fold_left(rounds | std::views::transform(&imaging_paint_round::kept), 1.0F, std::multiplies{});
    CHECK_THAT(passed, Catch::Matchers::WithinRel(150.0F, 1e-3F));
    CHECK_THAT(kept, Catch::Matchers::WithinRel(0.75F, 1e-3F));
}

TEST_CASE("A wash left until it dries keeps no water after its last round alone", "[painting]") {
    const std::array steps{wash(1.0e-4F, std::numeric_limits<float>::infinity())};
    const auto rounds = Stated::of(studio(1.0e-4F), steps, {.width = 512U, .height = 512U}).rounds();
    CHECK(rounds.back().kept == 0.0F);
    CHECK(std::ranges::count(rounds, 0.0F, &imaging_paint_round::kept) == 1);
}

TEST_CASE("Paint too stiff to run dries where it lies", "[painting]") {
    auto stiff = studio(1.0e-4F);
    stiff.water.viscosity = 1.0e+6F;
    const std::array steps{wash(1.0e-4F, std::numeric_limits<float>::infinity())};
    const auto rounds = Stated::of(stiff, steps, {.width = 256U, .height = 256U}).rounds();
    CHECK(rounds.size() == imaging_paint_limit_rounds);
    CHECK(std::ranges::all_of(rounds, [](const imaging_paint_round& round) static { return round.scale == 0U; }));
}

TEST_CASE("A painting is handed on after its last step, with the ground its last layer left", "[painting]") {
    const auto role = [](imaging_paint_role of) static { return std::uint64_t{1} << of; };
    const std::array steps{wash(1.0e-4F, 0.0F), imaging_paint_step{.kind = imaging_paint_step_kind_glaze}, wash(5.0e-5F, 0.0F)};
    const scheduling_request request{.width = 64U, .height = 64U, .wanted = role(imaging_paint_role_painting) | role(imaging_paint_role_ground)};
    const auto plan = Stated::of(studio(1.0e-4F), steps, request);
    CHECK(plan.passes("imaging_paint_lay").size() == 2U);
    CHECK(plan.passes("imaging_paint_glaze").size() == 1U);
    CHECK(plan.passes("imaging_paint_show").empty());
}

TEST_CASE("Paint a brush lays runs for the time its step states", "[painting]") {
    const auto passes = [](float seconds) static {
        const std::array steps{imaging_paint_step{.kind = imaging_paint_step_kind_brush, .drawing = 1U, .seconds = seconds, .brush = {.width = 0.01F, .film = 1.0e-4F, .length = 4.0F}}};
        return Stated::of(studio(1.0e-4F), steps, {.width = 256U, .height = 256U, .held = std::uint64_t{3} << imaging_paint_role_drawings}).rounds().size();
    };
    CHECK(passes(0.0F) == 0U);
    CHECK(passes(300.0F) >= imaging_paint_limit_rounds);
}

TEST_CASE("A brush without a drawing needs a picture to paint", "[painting]") {
    const std::array steps{imaging_paint_step{.kind = imaging_paint_step_kind_brush, .brush = {.width = 0.01F, .length = 4.0F}}};
    auto work = studio(1.0e-4F);
    work.steps = steps.data();
    work.step_count = 1U;
    const scheduling_request request{.width = 64U, .height = 64U};
    scheduling_refusal refusal{};
    CHECK(imaging_paint_plan(&work, &request, nullptr, 0U, &refusal) == 0U);
    CHECK(std::string_view{refusal.control} == "steps.drawing");
}

}
