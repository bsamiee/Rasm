#import <Metal/MTLBuffer.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <numbers>
#include <ranges>
#include <span>
#include <vector>

#include "metal/image.hpp"

extern "C" {
#include "graphics/effects/particles/populations.h"
}

namespace effects {

namespace {

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr metal_packed_float3x2 centered{.rows = {{1, 0}, {0, 1}, {0.5F, 0.5F}}};

auto places(float density, float spacing, float size, float gain, std::uint32_t levels, metal_distribution_parameters sizes) -> metal_scatter_parameters {
    metal_scatter_parameters made{};
    made.density = {.coverage = {}, .value = density, .least = 1};
    made.size = {.coverage = {}, .value = size, .least = 1};
    made.gain = {.coverage = {}, .value = gain, .least = 1};
    made.size_spread = sizes;
    made.ranks = {1, 0, 0, 0};
    made.seed = {.seed = 11, .period = 0, .stream = 3};
    made.spacing = spacing;
    made.recession = 1;
    made.levels = levels;
    made.layers = 1;
    return made;
}

auto clustered(float size) -> metal_population_parameters {
    constexpr metal_distribution_parameters graded{.table = {}, .law = metal_distribution_code_power, .location = 0, .spread = 1.6F, .least = 1, .most = 6, .reserved = 0};
    return {
        .elements = places(0.3F, 0.05F, size, 1, 3, graded),
        .clusters = places(1, 0.5F, 0.12F, 120, 1, {}),
        .cluster = {.core = 0.2F, .falloff = 2, .flattening = 0.4F, .segregation = 0.2F, .knots = 0.3F, .knot_radius = 0.2F, .edge = 0.25F, .knot_count = 3}
    };
}

auto emitted(const imaging::Image& image, const metal_population_parameters& population, std::uint32_t tiles, float contact = 0) -> std::vector<population_element> {
    struct Stored {
        std::uint32_t found;
        std::vector<population_element> held;
    };
    const auto emission = image.uniform(
        population_emission{.population = population, .within = centered, .origin = {-1, -1}, .tile = 2.0F / static_cast<float>(tiles), .clearance = 0, .contact = contact, .tiles = tiles});
    const auto side = std::bit_ceil(tiles);
    const auto stored = [&](std::uint32_t capacity) {
        const auto elements = test::metal::checked(image.gpu.buffer(capacity * sizeof(population_element)));
        const auto draw = image.uniform(population_draw{.count = 0, .capacity = capacity, .groups = {0, 1, 1}});
        const std::vector<test::metal::Step> steps{test::metal::Dispatch{
            .entry = "population_emit",
            .grid = MTLSizeMake(side * side, 1, 1),
            .buffers = {{.index = 0, .buffer = elements}, {.index = 1, .buffer = draw}, {.index = 2, .buffer = emission}},
        }};
        test::metal::checked(image.gpu.run(steps));
        const auto [found, room, groups] = test::metal::buffer_span<const population_draw>(draw).front();
        const auto held = std::min(found, room);
        CHECK(groups[0] == (held + population_batch - 1) / population_batch);
        return Stored{.found = found, .held = test::metal::buffer_span<const population_element>(elements) | std::views::take(held) | std::ranges::to<std::vector>()};
    };
    const auto wanted = stored(population_batch).found;
    REQUIRE(wanted > population_batch);
    const auto whole = stored(wanted);
    REQUIRE(whole.found == wanted);
    return whole.held;
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Every element belongs to one tile, however finely the region is cut", "[gpu][effects][populations]") {
    imaging::with_image(1, 1, [](const imaging::Image& image) {
        const auto keys = [&](std::uint32_t tiles) {
            auto held = emitted(image, clustered(0.004F), tiles) | std::views::transform(&population_element::key) | std::ranges::to<std::vector>();
            std::ranges::sort(held);
            return held;
        };
        const auto coarse = keys(16);
        CHECK(std::ranges::adjacent_find(coarse) == coarse.end());
        CHECK(coarse == keys(37));
    });
}

TEST_CASE("Elements kept in contact never overlap", "[gpu][effects][populations]") {
    imaging::with_image(1, 1, [](const imaging::Image& image) {
        const auto held = emitted(image, clustered(0.012F), 32, 1);
        const auto gap = [](const auto& pair) static {
            const auto& [one, other] = pair;
            return std::hypot(one.site.x - other.site.x, one.site.y - other.site.y) - one.size - other.size;
        };
        const auto apart = [](const auto& pair) static { return std::get<0>(pair).key < std::get<1>(pair).key; };
        CHECK(std::ranges::min(std::views::cartesian_product(held, held) | std::views::filter(apart) | std::views::transform(gap)) >= -1e-6F);
    });
}

TEST_CASE("Pixels carry the light of the stored elements at any resolution", "[gpu][effects][populations]") {
    const auto population = clustered(0.0015F);
    const auto stored = imaging::with_image(1, 1, [&](const imaging::Image& image) {
        const auto light = [](const population_element& element) static { return std::numbers::pi * element.size * element.size * element.gain * element.share; };
        return std::ranges::fold_left(emitted(image, population, 32) | std::views::transform(light), 0.0, std::plus{});
    });
    std::ranges::for_each(std::array{24UZ, 96UZ, 384UZ}, [&](std::size_t side) {
        const auto pixel = 2.0F / static_cast<float>(side);
        const auto seen = imaging::with_image(side, side, [&](const imaging::Image& image) {
            Population_layer layer{.population = population, .sprite = {}};
            layer.sprite.frame = {.rows = {{pixel, 0}, {0, pixel}, {-1, -1}}};
            layer.sprite.extent = {static_cast<float>(side), static_cast<float>(side)};
            layer.sprite.within = centered;
            layer.sprite.additivity = 1;
            layer.sprite.colors = 1;
            return image.pass("population_layer", {image.solid({1, 1, 1, 1})}, {image.uniform(layer)});
        });
        const auto total = std::ranges::fold_left(seen | std::views::transform([](const auto& texel) static { return static_cast<double>(texel[0]); }), 0.0, std::plus{}) * pixel * pixel;
        CAPTURE(side);
        CHECK_THAT(total, Catch::Matchers::WithinRel(stored, 0.01));
    });
}

}

}
