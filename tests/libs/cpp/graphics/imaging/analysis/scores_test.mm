#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <numbers>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "graphics/imaging/analysis/scores.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "metal/operation.hpp"

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

enum Score_role : std::uint32_t { score_role_picture, score_role_scores, score_role_table };

constexpr std::uint32_t side = 64U;
constexpr std::uint32_t texels = side * side;

auto rank_at(std::uint32_t at) -> std::uint32_t { return at * 1103U % texels; }

auto sample(std::uint32_t x, std::uint32_t y) -> std::array<float, 4> {
    const auto rank = rank_at(y * side + x);
    const auto share = (static_cast<float>(rank) + 0.5F) / static_cast<float>(texels);
    return {std::exp(4.0F * share), rank % 10U == 0U ? 1.0F : 0.0F, 0.25F, std::floor(16.0F * share) / 16.0F};
}

auto described(std::uint32_t levels) -> scheduling_resource {
    auto content = graphics::scheduling::plane(scheduling_format_rgba32_float, side, side);
    content.levels = levels;
    return content;
}

auto score_plan(const std::uint32_t* levels, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) -> std::size_t {
    using graphics::scheduling::as_role;
    using graphics::scheduling::Plan;
    return graphics::scheduling::stated(
        [&] {
            Plan plan{*request, score_role_table};
            const auto scores = described(*levels);
            static_cast<void>(graphics::imaging::scored(
                plan, plan.required(score_role_picture, plan.picture(scheduling_format_any)), as_role(score_role_scores, scores), as_role(score_role_table, graphics::imaging::score_table(scores))));
            return std::expected<Plan, scheduling_refusal>{std::move(plan)};
        },
        storage,
        size,
        refusal);
}

auto mean_of(std::span<const std::array<float, 4>> picture, std::size_t lane) -> double {
    return std::ranges::fold_left(picture | std::views::transform([=](const auto& texel) { return double{texel[lane]}; }), 0.0, std::plus{}) / static_cast<double>(picture.size());
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Scores are normal by the rank of each value and shared by equals, and their table leads from the values to the mean far away", "[gpu][analysis]") {
    constexpr std::uint32_t levels = std::bit_width(side);
    const auto width = graphics::imaging::score_table(described(levels)).extent[0];
    @autoreleasepool {
        const test::metal::Operation_stage stage{side, side};
        const test::metal::Supplied picture{.role = score_role_picture, .object = stage.plane(sample)};
        const auto scores = stage.picture(score_plan, 1U, score_role_scores, {picture});
        std::ranges::for_each(std::views::indices(texels), [&](std::uint32_t at) {
            CAPTURE(at);
            const auto below = 0.5 * std::erfc(-double{scores[at][0]} / std::numbers::sqrt2);
            CHECK_THAT(below, Catch::Matchers::WithinAbs((rank_at(at) + 0.5) / texels, 2e-3));
            CHECK_THAT(double{scores[at][2]}, Catch::Matchers::WithinAbs(0.0, 1e-3));
        });
        const auto table = stage.picture(score_plan, levels, score_role_table, {picture}, {.width = width, .height = levels});
        const auto values = std::views::indices(texels) | std::views::transform([](std::uint32_t at) static { return sample(at % side, at / side); }) | std::ranges::to<std::vector>();
        std::ranges::for_each(std::views::indices(4UZ), [&](std::size_t lane) {
            CAPTURE(lane);
            CHECK_THAT(mean_of(scores, lane), Catch::Matchers::WithinAbs(0.0, 5e-3));
            const auto [least, greatest] = std::ranges::minmax(values | std::views::transform([lane](const auto& texel) { return double{texel[lane]}; }));
            CHECK_THAT(double{table[0][lane]}, Catch::Matchers::WithinAbs(least, 1e-6));
            CHECK_THAT(double{table[width - 1U][lane]}, Catch::Matchers::WithinAbs(greatest, 1e-5 * greatest));
            const auto farthest = std::span{table}.last(width);
            const auto middle = 0.5 * (double{farthest[width / 2U - 1U][lane]} + double{farthest[width / 2U][lane]});
            CHECK_THAT(middle, Catch::Matchers::WithinAbs(mean_of(values, lane), 5e-3 * (greatest - least) + 1e-6));
        });
    }
}

}
