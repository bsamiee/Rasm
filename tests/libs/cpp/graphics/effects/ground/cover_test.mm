#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <array>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/scheduling/plan.hpp"

extern "C" {
#include "graphics/effects/ground/cover.h"
}

namespace effects {

namespace {

auto draws(const effect_ground_cover_scene& scene) -> std::vector<effect_ground_cover_frame> {
    const scheduling_request request{.width = 64, .height = 64};
    std::vector<std::max_align_t> storage(effect_ground_cover_plan(&scene, &request, nullptr, 0U, nullptr) / sizeof(std::max_align_t) + 1U);
    REQUIRE(effect_ground_cover_plan(&scene, &request, storage.data(), storage.size() * sizeof(std::max_align_t), nullptr) > 0U);
    const auto& plan = *static_cast<const scheduling_plan*>(__builtin_assume_aligned(storage.data(), alignof(scheduling_plan)));
    return graphics::scheduling::listed(plan.passes, plan.pass_count) | std::views::transform([](const scheduling_pass& pass) static {
        const auto arguments = graphics::scheduling::listed(pass.arguments, pass.argument_count);
        const auto held = std::ranges::find(arguments, sizeof(effect_ground_cover_frame), &scheduling_argument::size);
        REQUIRE(held != arguments.end());
        effect_ground_cover_frame frame{};
        std::memcpy(&frame, held->bytes, sizeof(frame));
        return frame;
    }) | std::ranges::to<std::vector>();
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A field holds the plants its density states, each patch in one draw, on a strip as on a square", "[ground]") {
    const std::array plants{effect_ground_plant{.height = {0.1F, 0.3F}, .half_width = 0.002F, .share = 3}, effect_ground_plant{.height = {0.5F, 0.8F}, .half_width = 0.002F, .share = 1}};
    const auto check = [&](packed_float2 area, float density) {
        effect_ground_cover_scene scene{
            .plants = plants.data(), .storm = {.spells = {{.wind = {.roughness = 0.03F, .gust_length = 20}}}, .count = 1}, .plant_count = plants.size(), .comparison = scheduling_comparison_less
        };
        scene.cover.area = area;
        scene.cover.density = density;
        scene.cover.distance = 50;
        scene.cover.widening = 1;
        const auto drawn = draws(scene);
        const auto patches = std::ranges::fold_left(drawn, 0U, [](std::uint32_t before, const effect_ground_cover_frame& part) static { return part.first == before ? part.end : 0U; });
        CHECK(patches == drawn.front().across * drawn.front().down);
        CHECK_THAT(double{patches} * drawn.front().blades, Catch::Matchers::WithinRel(double{area.x} * double{area.y} * double{density}, 0.02));
    };
    check({100, 100}, 100);
    check({400, 3}, 700);
}

}
