#import <Metal/Metal.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <simd/vector_types.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <numbers>
#include <ranges>
#include <vector>

#include "data/parameters/vectors.h"
#include "graphics/effects/effect.h"
#include "graphics/effects/particles/populations.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "metal/bindings.hxx"
#include "metal/buffer.hxx"
#include "metal/image.hxx"
#include "metal/operation.hxx"

namespace effects {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr packed_float3x2 centered{.rows = {{1, 0}, {0, 1}, {0.5F, 0.5F}}};

// --- [FIXTURES] ------------------------------------------------------------------------

auto clustered(float size) -> effect_population_scatter {
    constexpr shading_random_distribution graded{.table = {}, .law = shading_random_law_power, .location = 0, .spread = 1.6F, .least = 1, .most = 6, .reserved = 0};
    constexpr shading_random_seed seed{.seed = 11, .draw = 0, .stream = 3};
    return {
        .elements = {.density = 0.3F, .size = size, .gain = 1, .size_spread = graded, .ranks = {1, 0, 0, 0}, .seed = seed, .spacing = 0.025F, .recession = 1, .levels = 3, .layers = 1},
        .clusters = {.density = 1, .size = 0.06F, .gain = 60, .ranks = {1, 0, 0, 0}, .seed = seed, .spacing = 0.25F, .recession = 1, .levels = 1, .layers = 1},
        .cluster = {.core = 0.2F, .falloff = 2, .flattening = 0.4F, .segregation = 0.2F, .knots = 0.3F, .knot_radius = 0.2F, .edge = 0.25F, .knot_count = 3}
    };
}

auto with_population(auto run) -> void {
    test::metal::with_stage(1U, 1U, [&](const test::metal::Operation_stage& stage) {
        run([&](const effect_population_scatter& population, std::uint32_t tiles, float contact = 0) -> std::vector<effect_population_element> {
            effect_population asked{.emission = {.population = population, .within = centered, .origin = {-0.5F, -0.5F}, .tile = 1.0F / static_cast<float>(tiles), .contact = contact, .tiles = tiles}};
            const auto threads = std::size_t{tiles} * tiles * (population.elements.levels * population.elements.layers + 1U);
            const auto starts = stage.buffer<std::uint32_t>((threads / 4U + 1U) * 4U);
            const std::array counted{test::metal::Supplied{.role = effect_population_role_starts, .object = starts}};
            stage.run(effect_population_plan, asked, counted.front());
            asked.emission.capacity = test::metal::buffer_span<const std::uint32_t>(starts)[threads];
            REQUIRE(asked.emission.capacity > 32);
            CHECK(stage.items<std::uint32_t>(effect_population_plan, asked, effect_population_role_count, 1U, counted).front() == asked.emission.capacity);
            auto elements = stage.items<effect_population_element>(effect_population_plan, asked, effect_population_role_elements, asked.emission.capacity, counted);
            std::erase_if(elements, [](const effect_population_element& element) static { return element.share <= 0; });
            return elements;
        });
    });
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Every element belongs to one tile, however finely the region is cut", "[gpu][effects][populations]") {
    with_population([](const auto& emitted) static {
        const auto keys = [&](std::uint32_t tiles) -> std::vector<std::uint32_t> {
            auto held = emitted(clustered(0.002F), tiles) | std::views::transform(&effect_population_element::key) | std::ranges::to<std::vector>();
            std::ranges::sort(held);
            return held;
        };
        const auto coarse = keys(16);
        CHECK(std::ranges::adjacent_find(coarse) == coarse.end());
        CHECK(coarse == keys(37));
    });
}

TEST_CASE("Farther layers are stored first, in the same order every time", "[gpu][effects][populations]") {
    with_population([](const auto& emitted) static {
        auto population = clustered(0.002F);
        population.elements.layers = 3;
        population.elements.recession = 2;
        CHECK(std::ranges::equal(emitted(population, 16), emitted(population, 16), {}, &effect_population_element::key, &effect_population_element::key));
        population.clusters.density = 0;
        const auto stored = emitted(population, 16);
        CHECK(stored.front().scale < stored.back().scale);
        CHECK(std::ranges::is_sorted(stored, {}, &effect_population_element::scale));
    });
}

TEST_CASE("Elements kept in contact never overlap", "[gpu][effects][populations]") {
    with_population([](const auto& emitted) static {
        const auto held = emitted(clustered(0.006F), 32, 1);
        const auto nearest = [&](std::size_t at) {
            const auto& one = held[at];
            return std::ranges::min(held | std::views::drop(at + 1U) | std::views::transform([&](const effect_population_element& other) {
                return std::hypot(one.site.x - other.site.x, one.site.y - other.site.y) - one.size - other.size;
            }));
        };
        CHECK(std::ranges::min(std::views::indices(held.size() - 1U) | std::views::transform(nearest)) >= -1e-6F);
    });
}

TEST_CASE("Pixels carry the light of the stored elements at any resolution", "[native][gpu][effects][populations]") {
    with_population([](const auto& emitted) static {
        constexpr effect_placement everywhere{
            .mix = 1,
            .reads = 1,
            .blending = {.mode = shading_blend_mode_normal, .white = 1},
            .texel = {1, 1},
            .encoding = {.primaries = shading_color_primaries_rec709, .transfer = shading_color_transfer_linear}
        };
        constexpr std::array<_Float16, 4> white{1, 1, 1, 1};
        constexpr std::array palette{white, white};
        const auto population = clustered(0.00075F);
        const auto light = [](const effect_population_element& element) static { return std::numbers::pi * double(element.size * element.size * element.gain * element.share); };
        const auto stored = std::ranges::fold_left(emitted(population, 32) | std::views::transform(light), 0.0, std::plus{});
        std::ranges::for_each(std::array{24UZ, 96UZ, 384UZ}, [&](std::size_t side) {
            const auto pixel = 1.0 / static_cast<double>(side);
            const auto seen = imaging::with_image(side, side, [&](const imaging::Image& image) {
                const effect_population_layer layer{.population = population, .sprite = {.additivity = 1, .colors = 1}};
                const auto backdrop = image.solid({0, 0, 0, 1}, side, side);
                constexpr simd_uint4 lengths{sizeof(everywhere), sizeof(layer), palette.size(), 0U};
                return image.pass(
                    "effect_population_layer", {backdrop, backdrop}, {image.uniform(everywhere), image.uniform(layer), image.uniform(palette), image.uniform(MTLResourceID{}), image.uniform(lengths)});
            });
            const auto total = std::ranges::fold_left(seen | std::views::transform([](const auto& texel) static { return static_cast<double>(texel[0]); }), 0.0, std::plus{}) * pixel * pixel;
            CAPTURE(side);
            CHECK_THAT(total, Catch::Matchers::WithinRel(stored, 0.01));
        });
    });
}

}
