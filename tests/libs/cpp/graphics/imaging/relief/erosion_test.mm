#import <Metal/MTLDevice.h>
#import <Metal/MTLPixelFormat.h>
#import <Metal/MTLTexture.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <map>
#include <numbers>
#include <numeric>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "graphics/scheduling/plan.hpp"
#include "passes.hpp"

extern "C" {
#include "graphics/imaging/relief/erosion.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr auto weathered_side = 32UZ;

struct Weathered {
    std::vector<std::array<float, 4>> ground;
    std::vector<std::array<float, 4>> beside;
};

auto total(const std::vector<std::array<float, 4>>& states, std::array<double, 4> weights) -> double {
    return std::ranges::fold_left(states | std::views::transform([&](const auto& state) { return std::inner_product(state.begin(), state.end(), weights.begin(), 0.0); }), 0.0, std::plus{});
}

auto leveled(const Image& image, std::size_t side, auto height) -> id<MTLTexture> {
    MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:side height:side mipmapped:YES];
    descriptor.usage = MTLTextureUsageShaderRead;
    const id<MTLTexture> heights = [image.gpu.device() newTextureWithDescriptor:descriptor];
    const auto first = std::views::indices(side * side) | std::views::transform([&](std::size_t at) { return static_cast<float>(height(at % side, at / side)); }) | std::ranges::to<std::vector>();
    const auto left = std::ranges::fold_left(std::views::indices(heights.mipmapLevelCount), first, [&](const std::vector<float>& held, std::size_t level) {
        const auto width = side >> level;
        [heights replaceRegion:MTLRegionMake2D(0U, 0U, width, width) mipmapLevel:level withBytes:held.data() bytesPerRow:width * sizeof(float)];
        const auto half = width / 2U;
        return std::views::indices(half * half) | std::views::transform([&](std::size_t at) {
            const auto corner = (at / half) * 2U * width + (at % half) * 2U;
            return (held[corner] + held[corner + 1U] + held[corner + width] + held[corner + width + 1U]) / 4.0F;
        }) | std::ranges::to<std::vector>();
    });
    REQUIRE(left.empty());
    return heights;
}

auto weathered(const Image& image, const imaging_erosion& asked, std::map<std::uint32_t, id<MTLTexture>> planes, imaging_erosion_role read = imaging_erosion_role_ground) -> Weathered {
    const auto heights = planes.at(imaging_erosion_role_levels);
    const auto bit = [](std::uint32_t role) static { return std::uint64_t{1U} << role; };
    const scheduling_request request{
        .width = static_cast<std::uint32_t>(heights.width),
        .height = static_cast<std::uint32_t>(heights.height),
        .held = std::ranges::fold_left(planes | std::views::keys | std::views::transform(bit), std::uint64_t{}, std::bit_or{}),
        .wanted = bit(imaging_erosion_role_ground) | bit(read)
    };
    std::vector<std::max_align_t> storage(imaging_erosion_plan(&asked, &request, nullptr, 0U, nullptr) / sizeof(std::max_align_t) + 1U);
    REQUIRE(imaging_erosion_plan(&asked, &request, storage.data(), storage.size() * sizeof(std::max_align_t), nullptr) > 0U);
    const auto& plan = *static_cast<const scheduling_plan*>(__builtin_assume_aligned(storage.data(), alignof(scheduling_plan)));
    const Relief_passes passes{image};
    const auto placed = [&](const scheduling_resource& content) -> id<MTLTexture> {
        const auto made = [&] { return passes.target(MTLSizeMake(content.extent[0], content.extent[1], 1U), MTLPixelFormatRGBA32Float); };
        const bool named = content.source == scheduling_source_caller;
        return named ? planes.try_emplace(content.role, planes.contains(content.role) ? nil : made()).first->second : made();
    };
    const auto resources = graphics::scheduling::listed(plan.resources, plan.resource_count) | std::views::transform(placed) | std::ranges::to<std::vector>();
    const auto stepped = [&](const scheduling_pass& pass) {
        const auto arguments = graphics::scheduling::listed(pass.arguments, pass.argument_count);
        const auto of = [&](scheduling_argument_kind kind) {
            return arguments
                   | std::views::filter([kind](const scheduling_argument& argument) { return argument.kind == kind && (kind == scheduling_argument_kind_record || argument.resource != 0U); });
        };
        const auto texture = [&](const scheduling_argument& argument) { return test::metal::Texture_binding{.index = argument.slot, .texture = resources[argument.resource - 1U]}; };
        const auto record = [&](const scheduling_argument& argument) {
            const auto bytes = graphics::scheduling::listed(static_cast<const std::byte*>(argument.bytes), argument.size);
            return test::metal::Buffer_binding{.index = argument.slot, .buffer = checked(image.gpu.upload(bytes))};
        };
        return step(pass.function,
            MTLSizeMake(pass.grid[0], pass.grid[1], 1U),
            of(scheduling_argument_kind_texture) | std::views::transform(texture) | std::ranges::to<std::vector>(),
            of(scheduling_argument_kind_record) | std::views::transform(record) | std::ranges::to<std::vector>());
    };
    const auto steps = graphics::scheduling::listed(plan.passes, plan.pass_count) | std::views::transform(stepped) | std::ranges::to<std::vector<Step>>();
    auto ground = image.read(planes.at(imaging_erosion_role_ground), steps);
    return {.ground = std::move(ground), .beside = checked(image.gpu.read_texture<std::array<float, 4>>(planes.at(read)))};
}

auto domain_of(float texel, metal_wrap_mode_code wrap = metal_wrap_mode_code_periodic) -> Relief_domain { return {.texel_size = {texel, texel}, .across = wrap, .down = wrap}; }

auto rolling(double relief, double period) {
    return [=](std::size_t x, std::size_t y) {
        const double turn = 2.0 * std::numbers::pi / period;
        return relief * (std::sin(turn * static_cast<double>(x + 2U * y)) + (0.5 * std::cos(turn * static_cast<double>(3U * x))));
    };
}

constexpr Relief_erosion wall_storm{
    .storm = {.drift = {0.0F, 1.0F}, .rain = 0.01F, .film = 0.05F, .storms = 8.0F},
    .ground = {.travel = 0.25F, .gathering = 1.0F, .soaking = 6.0F, .drying = 0.001F, .repose = 1.4F, .strength = 3.0F, .capacity = 0.02F, .abrasion = 10.0F, .settling = 40.0F}
};

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A storm wears a meter of wall alike in a picture of one tile and of four", "[gpu][relief]") {
    with_image(weathered_side, weathered_side, [](const Image& image) static {
        constexpr auto large = 2U * weathered_side;
        constexpr float texel = 0x1p-7F;
        const imaging_erosion asked{.domain = domain_of(texel), .process = wall_storm};
        const auto height = rolling(0.004, double{weathered_side});
        const auto one = weathered(image, asked, {{imaging_erosion_role_levels, leveled(image, weathered_side, height)}}).ground;
        const auto four = weathered(image, asked, {{imaging_erosion_role_levels, leveled(image, large, height)}}).ground;
        const auto lost = [&](const auto& states, std::size_t side) {
            return std::ranges::fold_left(std::views::indices(side * side), 0.0, [&](double sum, std::size_t at) { return sum + height(at % side, at / side) - double{states[at][0]}; })
                   / static_cast<double>(side * side);
        };
        const auto worn = lost(one, weathered_side);
        CAPTURE(worn, lost(four, large));
        CHECK(worn > 1e-6);
        CHECK_THAT(lost(four, large), Catch::Matchers::WithinRel(worn, 1e-3));
        CHECK(std::ranges::all_of(std::views::indices(large * large), [&](std::size_t at) {
            const auto near = (at / large % weathered_side) * weathered_side + at % large % weathered_side;
            return std::abs(four[at][0] - one[near][0]) < 1e-6F && std::abs(four[at][1] - one[near][1]) < 1e-6F;
        }));
    });
}

TEST_CASE("All that a storm takes from the bed ends as loose matter, whatever the water still carries when it stops", "[gpu][relief]") {
    const auto wrap = GENERATE(metal_wrap_mode_code_periodic, metal_wrap_mode_code_clamp);
    const float narrowing = GENERATE(1.0F, 0.5F);
    const float gathering = GENERATE(0.0F, 4.0F);
    const float film = GENERATE(0.01F, 1.0F);
    with_image(weathered_side, weathered_side, [&](const Image& image) {
        constexpr float texel = 0x1p-7F;
        imaging_erosion asked{.domain = {.texel_size = {texel, texel * narrowing}, .across = wrap, .down = wrap}, .process = wall_storm};
        asked.process.ground.gathering = gathering;
        asked.process.storm.film = film;
        const auto height = rolling(0.004, double{weathered_side});
        const auto states = weathered(image, asked, {{imaging_erosion_role_levels, leveled(image, weathered_side, height)}}).ground;
        const auto before = std::ranges::fold_left(std::views::indices(states.size()), 0.0, [&](double sum, std::size_t at) { return sum + height(at % weathered_side, at / weathered_side); });
        const auto worn = before - total(states, {1.0, 0.0, 0.0, 0.0});
        CAPTURE(static_cast<int>(wrap), narrowing, gathering, film, worn);
        CHECK(worn / static_cast<double>(states.size()) > 1e-6);
        CHECK_THAT(total(states, {0.0, 1.0, 0.0, 0.0}), Catch::Matchers::WithinRel(worn, 1e-2));
        CHECK(std::ranges::all_of(
            states, [](const auto& state) static { return state[1] >= 0.0F && state[2] >= 0.0F && std::ranges::all_of(state, [](float value) static { return std::isfinite(value); }); }));
    });
}

TEST_CASE("Ten storms take ten times what one takes, and none takes nothing", "[gpu][relief]") {
    with_image(weathered_side, weathered_side, [](const Image& image) static {
        const auto height = rolling(0.004, double{weathered_side});
        const auto worn = [&](float storms) {
            imaging_erosion asked{.domain = domain_of(0x1p-7F), .process = wall_storm};
            asked.process.storm.storms = storms;
            const auto states = weathered(image, asked, {{imaging_erosion_role_levels, leveled(image, weathered_side, height)}}).ground;
            return -total(states, {1.0, 0.0, 0.0, 0.0});
        };
        const auto still = worn(0.0F);
        CHECK(std::abs(still) < 1e-5);
        CHECK_THAT(worn(1.0F) / worn(0.1F), Catch::Matchers::WithinRel(10.0, 0.05));
    });
}

TEST_CASE("Hard ground keeps its height while soft ground beside it washes out", "[gpu][relief]") {
    with_image(weathered_side, weathered_side, [](const Image& image) static {
        const imaging_erosion asked{.domain = domain_of(0x1p-7F), .process = wall_storm};
        const auto height = rolling(0.004, double{weathered_side});
        const auto hard = [](std::size_t y) static { return y / 8U % 2U == 0U; };
        const auto hardness = image.plane(weathered_side, weathered_side, [&](std::size_t, std::size_t y) { return std::array{hard(y) ? 1.0F : 0.0F, 0.0F, 0.0F, 0.0F}; });
        const auto states = weathered(image, asked, {{imaging_erosion_role_levels, leveled(image, weathered_side, height)}, {imaging_erosion_role_hardness, hardness}}).ground;
        const auto lost = [&](bool wanted) {
            const auto rows = std::views::indices(states.size())
                              | std::views::filter([&](std::size_t at) { return hard(at / weathered_side) == wanted && at / weathered_side % 8U >= 3U && at / weathered_side % 8U < 5U; });
            return std::ranges::fold_left(rows, 0.0, [&](double sum, std::size_t at) { return sum + height(at % weathered_side, at / weathered_side) - double{states[at][0]}; });
        };
        CAPTURE(lost(true), lost(false));
        CHECK(lost(false) > 1e-6);
        CHECK(lost(true) < 0.2 * lost(false));
    });
}

TEST_CASE("Slanted rain wets the face turned to it, and a ledge keeps it off what lies behind", "[gpu][relief]") {
    const auto slant = GENERATE(-0.5F, 0.5F);
    with_image(weathered_side, weathered_side, [&](const Image& image) {
        constexpr float texel = 0.5F;
        const auto domain = domain_of(texel);
        const auto arriving = [&](auto height, float leaning, float scatter) {
            Relief_erosion rates{};
            rates.storm.slant = {leaning, 0.0F};
            rates.storm.scatter = scatter;
            return image.pass("imaging_erosion_arrival", {leveled(image, weathered_side, height)}, {image.uniform(rates), image.uniform(domain)});
        };
        constexpr double turn = 2.0 * std::numbers::pi / double{weathered_side};
        const auto wet = arriving([](std::size_t x, std::size_t) static { return std::sin(turn * static_cast<double>(x)); }, slant, 0.0F);
        CHECK_THAT(total(wet, {1.0, 0.0, 0.0, 0.0}) / static_cast<double>(wet.size()), Catch::Matchers::WithinAbs(1.0, 1e-3));
        image.each_pixel(wet, [&](std::size_t x, std::size_t y, const auto& state) {
            CAPTURE(x, y);
            CHECK_THAT(state[0], Catch::Matchers::WithinAbs(1.0 + (double{slant} * std::cos(turn * static_cast<double>(x)) * std::sin(turn) / double{texel}), 1e-3));
        });
        const auto ledge = arriving([](std::size_t x, std::size_t) static { return x == 15U || x == 16U ? 4.0 : 0.0; }, 4.0F * slant, 0.2F);
        const auto beyond = [&](std::size_t away) { return ledge[(8U * weathered_side) + (slant > 0.0F ? 16U + away : 15U - away)][0]; };
        CHECK(beyond(4U) < 0.01F);
        CHECK(ledge[(8U * weathered_side) + (slant > 0.0F ? 8U : 23U)][0] > 0.9F);
    });
}

TEST_CASE("Wind clears open ground and leaves loose matter in the still air behind a ridge", "[gpu][relief]") {
    const auto blowing = GENERATE(-0.8F, 0.8F);
    with_image(weathered_side, weathered_side, [&](const Image& image) {
        constexpr double depth = 0.25;
        const auto heights = leveled(image, weathered_side, [](std::size_t x, std::size_t) static { return depth + (x == 4U || x == 5U ? 1.0 : 0.0); });
        const auto loose = image.solid({static_cast<float>(depth), 0.0F, 0.0F, 0.0F}, weathered_side, weathered_side);
        const auto blown = [&](float wake) {
            const imaging_erosion asked{
                .domain = domain_of(1.0F), .process = {.storm = {.push = {blowing, 0.0F}, .wake = wake, .storms = 1.0F}, .ground = {.travel = 15.0F, .repose = 0.5F, .strength = 1.0e6F}}
            };
            return std::ranges::fold_left(std::views::indices(24), std::pair{heights, loose}, [&](const auto& held, int) {
                const auto states = weathered(image, asked, {{imaging_erosion_role_levels, held.first}, {imaging_erosion_role_loose, held.second}}).ground;
                const auto at = [&](std::size_t x, std::size_t y) { return states[(y * weathered_side) + x]; };
                return std::pair{
                    leveled(image, weathered_side, [&](std::size_t x, std::size_t y) { return double{at(x, y)[0]} + double{at(x, y)[1]}; }),
                    image.plane(weathered_side, weathered_side, [&](std::size_t x, std::size_t y) { return std::array{at(x, y)[1], 0.0F, 0.0F, 0.0F}; })
                };
            }).second;
        };
        const auto behind = [&](id<MTLTexture> left) {
            const auto states = checked(image.gpu.read_texture<std::array<float, 4>>(left));
            return std::ranges::fold_left(
                       std::views::iota(1UZ, 4UZ) | std::views::transform([&](std::size_t away) { return double{states[blowing > 0.0F ? 5U + away : 4U - away][0]}; }), 0.0, std::plus{})
                   / 3.0;
        };
        const auto still = behind(blown(0.2F));
        const auto open = behind(blown(0.0F));
        CAPTURE(blowing, still, open);
        CHECK(still >= 0.99 * depth);
        CHECK(open < 0.2 * depth);
    });
}

TEST_CASE("Loose grains slide to their angle of repose and keep their volume", "[gpu][relief]") {
    const float repose = GENERATE(0.4F, 0.8F);
    with_image(weathered_side, weathered_side, [&](const Image& image) {
        const auto pile = [](std::size_t x, std::size_t y) static { return std::max(0.0, 8.0 - (2.0 * std::hypot(static_cast<double>(x) - 15.5, static_cast<double>(y) - 15.5))); };
        const imaging_erosion asked{.domain = domain_of(1.0F, metal_wrap_mode_code_clamp), .process = {.storm = {.storms = 1.0F}, .ground = {.travel = 15.0F, .repose = repose, .strength = 1.0e6F}}};
        const auto loose = image.plane(weathered_side, weathered_side, [&](std::size_t x, std::size_t y) { return std::array{static_cast<float>(pile(x, y)), 0.0F, 0.0F, 0.0F}; });
        const auto settled = std::ranges::fold_left(std::views::indices(60), checked(image.gpu.read_texture<std::array<float, 4>>(loose)), [&](const auto& held, int) {
            const auto lying = [&](std::size_t x, std::size_t y) { return held[(y * weathered_side) + x][0]; };
            const auto states = weathered(image, asked, {{imaging_erosion_role_levels, leveled(image, weathered_side, lying)}, {imaging_erosion_role_loose, image.plane(held, weathered_side)}}).ground;
            return states | std::views::transform([](const auto& state) static { return std::array{state[1], 0.0F, 0.0F, 0.0F}; }) | std::ranges::to<std::vector>();
        });
        const auto height = [&](std::size_t x, std::size_t y) { return settled[(y * weathered_side) + x][0]; };
        const auto steepest = std::ranges::max(std::views::indices(weathered_side * (weathered_side - 1U)) | std::views::transform([&](std::size_t at) {
            const auto x = (at / weathered_side) + 1U;
            const auto y = at % weathered_side;
            return std::max(std::abs(height(x, y) - height(x - 1U, y)), std::abs(height(y, x) - height(y, x - 1U)));
        }));
        CAPTURE(repose, steepest);
        CHECK(steepest < 1.01F * repose);
        CHECK(steepest > 0.95F * repose);
        CHECK_THAT(total(settled, {1.0, 0.0, 0.0, 0.0}), Catch::Matchers::WithinRel(total(checked(image.gpu.read_texture<std::array<float, 4>>(loose)), {1.0, 0.0, 0.0, 0.0}), 1e-4));
    });
}

TEST_CASE("What water dissolves from one place dries below it and nowhere else, all of it", "[gpu][relief]") {
    with_image(weathered_side, weathered_side, [](const Image& image) static {
        constexpr float texel = 0x1p-7F;
        constexpr float dissolving = 0.0001F;
        imaging_erosion asked{.domain = domain_of(texel, metal_wrap_mode_code_clamp), .process = wall_storm};
        asked.process.ground.dissolving = {dissolving, 0.0F};
        asked.process.ground.gathering = 4.0F;
        const auto fixing = [](std::size_t x, std::size_t y) static { return x >= 15U && x < 17U && y == 4U; };
        const auto sources = image.plane(weathered_side, weathered_side, [&](std::size_t x, std::size_t y) { return std::array{fixing(x, y) ? 1.0F : 0.0F, 0.0F, 0.0F, 0.0F}; });
        const auto flat = leveled(image, weathered_side, [](std::size_t, std::size_t) static { return 0.0; });
        const auto crust = weathered(image, asked, {{imaging_erosion_role_levels, flat}, {imaging_erosion_role_sources, sources}}, imaging_erosion_role_crust).beside;
        const auto within = [&](auto holds) {
            return std::ranges::fold_left(std::views::indices(crust.size()) | std::views::filter([&](std::size_t at) { return holds(at % weathered_side, at / weathered_side); }),
                0.0,
                [&](double sum, std::size_t at) { return sum + double{crust[at][0]}; });
        };
        const auto all = within([](std::size_t, std::size_t) static { return true; });
        CAPTURE(all);
        CHECK(all > 0.5 * 2.0 * double{dissolving * asked.process.storm.storms});
        CHECK(all < 1.01 * 2.0 * double{dissolving * asked.process.storm.storms});
        CHECK(within([](std::size_t, std::size_t y) static { return y < 3U; }) < 0.05 * all);
        CHECK(within([](std::size_t x, std::size_t y) static { return x >= 10U && x < 22U && y >= 4U; }) > 0.8 * all);
    });
}

}
