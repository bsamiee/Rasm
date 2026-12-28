#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <ranges>
#include <string_view>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "graphics/scheduling/plan.hpp"
#include "metal/operation.hpp"

extern "C" {
#include "graphics/imaging/filters/convolution.h"
}

namespace imaging {

namespace {

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr std::uint32_t width = 128U;
constexpr std::uint32_t height = 96U;

struct Spread {
    std::uint32_t width;
    std::uint32_t height;
    std::vector<float> shares;

    Spread(std::uint32_t across, std::uint32_t down, std::regular_invocable<std::int32_t, std::int32_t> auto share)
        : width{across}, height{down} {
        std::ranges::transform(std::views::indices(across * down), std::back_inserter(shares), [&](std::uint32_t at) {
            return static_cast<float>(std::invoke(share, static_cast<std::int32_t>(at % across), static_cast<std::int32_t>(at / across)));
        });
        const auto total = std::ranges::fold_left(shares, 0.0F, std::plus{});
        std::ranges::transform(shares, shares.begin(), [total](float held) { return held / total; });
    }

    auto laid_on(const std::vector<float>& scene) const -> std::vector<float> {
        const auto light = [&](std::uint32_t at) {
            return std::ranges::fold_left(std::views::enumerate(shares), 0.0F, [&](float sum, const auto& tap) {
                const auto [index, share] = tap;
                const auto place = static_cast<std::uint32_t>(index);
                const auto x = std::clamp(static_cast<std::int32_t>(at % imaging::width + width / 2U) - static_cast<std::int32_t>(place % width), 0, static_cast<std::int32_t>(imaging::width) - 1);
                const auto y = std::clamp(static_cast<std::int32_t>(at / imaging::width + height / 2U) - static_cast<std::int32_t>(place / width), 0, static_cast<std::int32_t>(imaging::height) - 1);
                return sum + share * scene[static_cast<std::size_t>(y) * imaging::width + static_cast<std::size_t>(x)];
            });
        };
        return std::views::indices(imaging::width * imaging::height) | std::views::transform(light) | std::ranges::to<std::vector>();
    }
};

auto lens() -> Spread {
    return {9U, 9U, [](std::int32_t x, std::int32_t y) static { return std::hypot(x - 4, y - 4) <= 4.3 ? 1.0F : 0.0F; }};
}

auto shake() -> Spread {
    return {13U, 9U, [](std::int32_t x, std::int32_t y) static { return (y == 0 ? 1.0F : 0.0F) + (x == 12 ? 0.5F : 0.0F); }};
}

auto scene(std::regular_invocable<std::uint32_t, std::uint32_t> auto light) -> std::vector<float> {
    return std::views::indices(width * height)
           | std::views::transform([&](std::uint32_t at) { return static_cast<float>(std::invoke(light, at % width, at / width)); })
           | std::ranges::to<std::vector>();
}

auto checks() -> std::vector<float> {
    return scene([](std::uint32_t x, std::uint32_t y) static { return (x / 8U + y / 16U) % 2U == 0U ? 0.05F : 0.6F; });
}

auto settings_for(const Spread& spread) -> imaging_deconvolution {
    return {
        .filter = {.width = spread.width, .height = spread.height, .noise = 0.001F, .smoothness = 10.0F},
        .overshoot = 0.5F,
        .clipping = std::numeric_limits<float>::infinity(),
        .rounds = 1U,
        .across = metal_wrap_mode_code_clamp,
        .down = metal_wrap_mode_code_clamp
    };
}

auto restored(const std::vector<float>& picture, const Spread& spread, const imaging_deconvolution& settings) -> std::vector<float> {
    const test::metal::Operation_stage stage{width, height};
    const auto gray = [](float light) static { return std::array{light, light, light, 1.0F}; };
    const auto texels = stage.picture(imaging_deconvolution_plan,
        settings,
        imaging_deconvolution_role_restored,
        {{.role = imaging_deconvolution_role_picture, .object = stage.plane([&](std::uint32_t x, std::uint32_t y) { return gray(picture[y * width + x]); })},
            {.role = imaging_deconvolution_role_spread,
                .object = stage.plane({spread.width, spread.height}, [&](std::uint32_t x, std::uint32_t y) { return gray(spread.shares[y * spread.width + x]); })}});
    return texels | std::views::transform([](const std::array<float, 4>& texel) static { return texel[1]; }) | std::ranges::to<std::vector>();
}

auto distance_between(const std::vector<float>& picture, const std::vector<float>& truth, std::predicate<std::uint32_t, std::uint32_t> auto counts) -> double {
    const auto squares = std::views::indices(width * height)
                         | std::views::filter([&](std::uint32_t at) { return std::invoke(counts, at % width, at / width); })
                         | std::views::transform([&](std::uint32_t at) { return std::pow(static_cast<double>(picture[at]) - static_cast<double>(truth[at]), 2.0); })
                         | std::ranges::to<std::vector>();
    return std::sqrt(std::ranges::fold_left(squares, 0.0, std::plus{}) / static_cast<double>(squares.size()));
}

template <typename Read>
auto with_plan(const imaging_deconvolution& settings, Read read) {
    const scheduling_request request{.width = 1920U, .height = 1080U, .held = (1ULL << imaging_deconvolution_role_picture) | (1ULL << imaging_deconvolution_role_spread)};
    std::vector<std::max_align_t> storage(imaging_deconvolution_plan(&settings, &request, nullptr, 0U, nullptr) / sizeof(std::max_align_t) + 1U);
    REQUIRE(imaging_deconvolution_plan(&settings, &request, storage.data(), storage.size() * sizeof(std::max_align_t), nullptr) > 0U);
    return std::invoke(read, *static_cast<const scheduling_plan*>(__builtin_assume_aligned(storage.data(), alignof(scheduling_plan))));
}

auto filter_identity(const imaging_deconvolution& settings) -> std::uint64_t {
    return with_plan(settings, [](const scheduling_plan& plan) static {
        const auto resources = data::outcomes::borrowed(plan.resources, plan.resource_count);
        const auto filter = std::ranges::find_if(
            resources, [](const scheduling_resource& resource) static { return resource.source == scheduling_source_prepared && resource.role == imaging_deconvolution_role_filter; });
        REQUIRE(filter != resources.end());
        return filter->identity;
    });
}

auto rounds_stated(const imaging_deconvolution& settings) -> std::ptrdiff_t {
    return with_plan(settings, [](const scheduling_plan& plan) static {
        return std::ranges::count(data::outcomes::borrowed(plan.passes, plan.pass_count), std::string_view{"imaging_deconvolution_unclipped"}, [](const scheduling_pass& pass) static {
            return std::string_view{pass.function};
        });
    });
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Detail a lens or a shake spread comes back to where it was", "[gpu][filters]") {
    const auto spread = GENERATE(as<Spread>{}, lens(), shake());
    CAPTURE(spread.width);
    @autoreleasepool {
        const auto truth = checks();
        const auto blurred = spread.laid_on(truth);
        const auto inside = [](std::uint32_t x, std::uint32_t y) static { return x >= 16U && x < width - 16U && y >= 16U && y < height - 16U; };
        CHECK(distance_between(restored(blurred, spread, settings_for(spread)), truth, inside) < 0.4 * distance_between(blurred, truth, inside));
    }
}

TEST_CASE("Without overshoot a restored pixel stays within the light its spread covers", "[gpu][filters]") {
    @autoreleasepool {
        const auto spread = lens();
        const auto blurred = spread.laid_on(checks());
        auto settings = settings_for(spread);
        settings.overshoot = 0.0F;
        const auto actual = restored(blurred, spread, settings);
        const auto beyond = [&](std::uint32_t at) {
            const auto [x, y] = std::pair{at % width, at / width};
            const auto near = std::views::cartesian_product(std::views::iota(x - std::min(x, 4U), std::min(x + 5U, width)), std::views::iota(y - std::min(y, 4U), std::min(y + 5U, height)))
                              | std::views::transform([&](const auto& place) { return blurred[std::get<1>(place) * width + std::get<0>(place)]; })
                              | std::ranges::to<std::vector>();
            const auto [least, greatest] = std::ranges::minmax(near);
            return std::max(least - actual[at], actual[at] - greatest);
        };
        CHECK(std::ranges::max(std::views::indices(width * height) | std::views::transform(beyond)) < 1e-6F);
    }
}

TEST_CASE("Rounds that estimate clipped light clear the surroundings of a lamp", "[gpu][filters]") {
    @autoreleasepool {
        const auto spread = lens();
        const auto away = [](std::uint32_t x, std::uint32_t y) static { return std::hypot(static_cast<double>(x) - 64.0, static_cast<double>(y) - 48.0); };
        const auto truth = scene([&](std::uint32_t x, std::uint32_t y) { return away(x, y) <= 4.0 ? 6.0F : 0.1F; });
        const auto recorded = spread.laid_on(truth) | std::views::transform([](float light) static { return std::min(light, 1.0F); }) | std::ranges::to<std::vector>();
        auto settings = settings_for(spread);
        settings.filter = {.width = spread.width, .height = spread.height, .noise = 0.003F, .smoothness = 0.0F};
        settings.overshoot = 0.1F;
        settings.clipping = 1.0F;
        const auto around = [&](std::uint32_t x, std::uint32_t y) { return away(x, y) > 6.0; };
        const auto error_after = [&](std::uint32_t rounds) {
            settings.rounds = rounds;
            return distance_between(restored(recorded, spread, settings), truth, around);
        };
        CHECK(error_after(6U) < 0.7 * error_after(1U));
        CHECK(error_after(6U) < 0.9 * distance_between(recorded, truth, around));
    }
}

TEST_CASE("A restoring filter is kept until its spread or its noise changes, and rounds are stated where light can clip", "[filters]") {
    const auto settings = settings_for(lens());
    auto freer = settings;
    freer.overshoot = 2.0F;
    freer.clipping = 1.0F;
    freer.rounds = 4U;
    auto noisier = settings;
    noisier.filter.noise = 0.01F;
    CHECK(filter_identity(freer) == filter_identity(settings));
    CHECK(filter_identity(noisier) != filter_identity(settings));
    CHECK(rounds_stated(freer) == 3);
    freer.clipping = std::numeric_limits<float>::infinity();
    CHECK(rounds_stated(freer) == 0);
}

}
