#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <ranges>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "graphics/scheduling/plan.h"

extern "C" {
#include "graphics/effects/ground/cover.h"
}

namespace effects {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A field holds the plants its density states, each patch in one draw, on a strip as on a square", "[ground]") {
    const auto [across, down, density] = GENERATE(table<float, float, float>({{100.0F, 100.0F, 100.0F}, {400.0F, 3.0F, 700.0F}}));
    CAPTURE(across, down, density);
    constexpr effect_ground_plant plant{.height = {0.1F, 0.3F}, .half_width = 0.002F, .share = 1};
    const effect_ground_cover_scene scene{
        .plants = &plant,
        .storm = {.spells = {{.wind = {.roughness = 0.03F, .gust_length = 20}}}, .count = 1},
        .cover = {.area = {across, down}, .density = density, .distance = 50, .widening = 1},
        .plant_count = 1,
        .comparison = scheduling_comparison_less
    };
    const scheduling_request request{.width = 64, .height = 64};
    std::vector<std::max_align_t> storage(effect_ground_cover_plan(&scene, &request, nullptr, 0U, nullptr) / sizeof(std::max_align_t) + 1U);
    REQUIRE(effect_ground_cover_plan(&scene, &request, storage.data(), storage.size() * sizeof(std::max_align_t), nullptr) > 0U);
    const auto& plan = *static_cast<const scheduling_plan*>(__builtin_assume_aligned(storage.data(), alignof(scheduling_plan)));
    const auto frames = data::outcomes::borrowed(plan.passes, plan.pass_count) | std::views::transform([](const scheduling_pass& pass) static {
        const auto arguments = data::outcomes::borrowed(pass.arguments, pass.argument_count);
        effect_ground_cover_frame frame{};
        std::memcpy(&frame, std::ranges::find(arguments, sizeof(frame), &scheduling_argument::size)->bytes, sizeof(frame));
        return frame;
    }) | std::ranges::to<std::vector>();
    const auto patches = std::ranges::fold_left(frames, 0U, [](std::uint32_t before, const effect_ground_cover_frame& part) static { return part.first == before ? part.end : 0U; });
    CHECK_THAT(double{patches} * frames.front().blades, Catch::Matchers::WithinRel(double{across} * double{down} * double{density}, 0.02));
}

}
