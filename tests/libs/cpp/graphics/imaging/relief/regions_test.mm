#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <map>
#include <numbers>
#include <queue>
#include <random>
#include <ranges>
#include <set>
#include <string>
#include <utility>
#include <vector>

#include "passes.hpp"

extern "C" {
#include "graphics/imaging/relief/regions.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr int region_width = 37;
constexpr int region_height = 29;
constexpr std::uint32_t region_capacity = 1024U;

struct Flooded {
    std::vector<std::array<int, 2>> placed{};
    bool endless{};
};

struct Flooding {
    std::vector<int> labels = std::vector<int>(region_width * region_height, -1);
    std::vector<Flooded> regions{};

    Flooding(const std::vector<bool>& mask, bool periodic, bool diagonal) {
        const auto wrapped = [](int at, int size) static { return ((at % size) + size) % size; };
        for (const int seed : std::views::iota(0, region_width * region_height) | std::views::filter([&](int at) { return mask[static_cast<std::size_t>(at)]; })) {
            if (labels[static_cast<std::size_t>(seed)] >= 0) {
                continue;
            }
            const int label = static_cast<int>(regions.size());
            Flooded found{};
            std::map<int, std::array<int, 2>> placed{{seed, {seed % region_width, seed / region_width}}};
            std::queue<int> open{{seed}};
            labels[static_cast<std::size_t>(seed)] = label;
            for (; !open.empty(); open.pop()) {
                const auto [x, y] = placed.at(open.front());
                for (const auto [dx, dy] : std::views::cartesian_product(std::views::iota(-1, 2), std::views::iota(-1, 2))) {
                    const int u = wrapped(x + dx, region_width);
                    const int v = wrapped(y + dy, region_height);
                    const bool crossed = std::abs(wrapped(x, region_width) + dx - u) + std::abs(wrapped(y, region_height) + dy - v) > 0;
                    const int next = (v * region_width) + u;
                    const bool adjacent = std::abs(dx) + std::abs(dy) == 1 || (diagonal && std::abs(dx * dy) == 1);
                    if (!adjacent || (crossed && !periodic) || !mask[static_cast<std::size_t>(next)]) {
                        continue;
                    }
                    const auto [held, fresh] = placed.try_emplace(next, std::array{x + dx, y + dy});
                    found.endless |= held->second != std::array{x + dx, y + dy};
                    labels[static_cast<std::size_t>(next)] = label;
                    fresh ? open.push(next) : void();
                }
            }
            found.placed.assign_range(placed | std::views::values);
            regions.push_back(std::move(found));
        }
    }
};

auto masked(const std::string& form, unsigned seed) -> std::vector<bool> {
    std::mt19937 engine{seed};
    std::bernoulli_distribution draw{form == "sparse" ? 0.42 : 0.6};
    const auto spiral = [](int at) static {
        const double x = ((at % region_width) + 11) % region_width - 18.0;
        const double y = ((at / region_width) + 9) % region_height - 14.0;
        const double turn = (std::hypot(x, y) / 5.0) + (std::atan2(y, x) / (2.0 * std::numbers::pi));
        return turn - std::floor(turn) < 0.5;
    };
    return std::views::iota(0, region_width * region_height) | std::views::transform([&](int at) { return form == "spiral" ? spiral(at) : draw(engine); }) | std::ranges::to<std::vector>();
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Regions match a flood fill on a sheet and a torus with their area, centroid and extent", "[gpu][relief]") {
    const auto form = GENERATE(std::string{"sparse"}, std::string{"dense"}, std::string{"spiral"});
    const bool periodic = GENERATE(false, true);
    const bool diagonal = GENERATE(false, true);
    constexpr float texel = 0.25F;
    with_image(region_width, region_height, [&](const Image& image) {
        const auto mask = masked(form, 7U);
        const Flooding expected{mask, periodic, diagonal};
        const Relief_passes passes{image};
        const auto wrap = periodic ? metal_wrap_mode_code_periodic : metal_wrap_mode_code_clamp;
        const Relief_domain domain{.texel_size = {texel, texel}, .across = wrap, .down = wrap};
        const Region_rule rule{.domain = domain, .low = 0.5F, .high = 1.5F, .step = 1.0F, .channel = 0U, .diagonal = diagonal ? 1U : 0U, .capacity = region_capacity};
        const auto values = image.plane(region_width, region_height, [&](std::size_t x, std::size_t y) { return std::array{mask[(y * region_width) + x] ? 1.0F : 0.0F, 0.0F, 0.0F, 1.0F}; });
        const auto regions = passes.storage(region_capacity * sizeof(Region));
        const auto charts = passes.target(MTLPixelFormatR32Uint);
        const auto locals = passes.target();
        const std::array<std::uint32_t, 2> extent{region_width, region_height};
        const std::vector<test::metal::Buffer_binding> buffers{{.index = 0U, .buffer = image.uniform(rule)},
            {.index = 2U, .buffer = passes.storage(region_width * region_height * sizeof(std::uint32_t))},
            {.index = 3U, .buffer = passes.storage((region_height + 1U) * sizeof(std::uint32_t))},
            {.index = 4U, .buffer = passes.storage(region_capacity * sizeof(Region_piece))},
            {.index = 5U, .buffer = passes.storage(region_capacity * sizeof(Region_moments))},
            {.index = 6U, .buffer = regions},
            {.index = 7U, .buffer = checked(image.gpu.upload(extent))}};
        auto framing = buffers;
        framing.front().buffer = image.uniform(Region_stock{.domain = domain, .spread = {}, .turn = 0.0F, .seed = 0U});
        const auto rows = MTLSizeMake(region_height, 1U, 1U);
        const auto once = MTLSizeMake(1U, 1U, 1U);
        const std::array steps{step("region_runs", rows, {{.index = 0U, .texture = values}}, buffers),
            step("region_joins", image.extent, {{.index = 0U, .texture = values}}, buffers),
            step("region_roots", image.extent, {}, buffers),
            step("region_offsets", once, {}, buffers),
            step("region_numbers", rows, {}, buffers),
            step("region_seams", once, {{.index = 0U, .texture = values}}, buffers),
            step("region_measures", rows, {}, buffers),
            step("region_shapes", MTLSizeMake(region_capacity, 1U, 1U), {}, buffers),
            step("region_frames", image.extent, {{.index = 0U, .texture = charts}, {.index = 1U, .texture = locals}}, framing)};
        const auto numbers = image.read<std::uint32_t>(charts, steps);
        const auto measured = checked(image.gpu.read<Region>(regions));
        CAPTURE(form, periodic, diagonal);
        const auto pairs = std::views::zip(expected.labels, numbers) | std::ranges::to<std::set<std::pair<int, std::uint32_t>>>();
        const auto distinct = [&](auto side) { return (pairs | std::views::transform(side) | std::ranges::to<std::set>()).size(); };
        REQUIRE(distinct([](const auto& pair) static { return pair.first; }) == pairs.size());
        REQUIRE(distinct([](const auto& pair) static { return pair.second; }) == pairs.size());
        REQUIRE(expected.regions.size() > (form == "spiral" ? 0UZ : 1UZ));
        std::ranges::for_each(pairs | std::views::filter([](const auto& pair) static { return pair.first >= 0; }), [&](const auto& pair) {
            const auto& flooded = expected.regions[static_cast<std::size_t>(pair.first)];
            const auto& region = measured[pair.second];
            const auto count = static_cast<double>(flooded.placed.size());
            const auto mean = [&](auto term) { return std::ranges::fold_left(flooded.placed | std::views::transform(term), 0.0, std::plus{}) / count; };
            const double x = mean([](const auto& at) static { return at[0] + 0.5; });
            const double y = mean([](const auto& at) static { return at[1] + 0.5; });
            const double xx = mean([&](const auto& at) { return std::pow(at[0] + 0.5 - x, 2.0); }) + (1.0 / 12.0);
            const double yy = mean([&](const auto& at) { return std::pow(at[1] + 0.5 - y, 2.0); }) + (1.0 / 12.0);
            const auto off = [&](double from, double to, int size) { return periodic ? std::abs(std::remainder(from - to, size)) : std::abs(from - to); };
            CAPTURE(pair.second);
            CHECK(std::abs(region.area - (count * texel * texel)) < 1e-4);
            CHECK((region.endless != 0U) == flooded.endless);
            CHECK((flooded.endless || off(region.centroid.x / double{texel}, x, region_width) < 1e-3));
            CHECK((flooded.endless || off(region.centroid.y / double{texel}, y, region_height) < 1e-3));
            const double squares = std::pow(region.half_extent.x / double{texel}, 2.0) + std::pow(region.half_extent.y / double{texel}, 2.0);
            CHECK((flooded.endless || std::abs(squares - (3.0 * (xx + yy))) < 1e-3 * squares));
        });
    });
}

}
