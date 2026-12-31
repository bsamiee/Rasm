#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <span>
#include <string_view>
#include <utility>
#include <vector>

#include "materials/appearance.hxx"
#include "materials/library.hxx"
#include "materials/references.hxx"
#include "metal/compute_harness.hxx"

namespace material {

namespace {

using test::appearance::Measure;
using test::appearance::Window;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::size_t side = 512U;
constexpr int texel = -9;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto luminance(const std::array<float, 4>& color) -> float { return 0.2126F * color[0] + 0.7152F * color[1] + 0.0722F * color[2]; }

auto moved(const auto& values, auto from) {
    return std::views::indices(values.size()) | std::views::transform([&](std::size_t at) { return values[from(at)]; }) | std::ranges::to<std::vector>();
}

auto softened(const std::vector<float>& values) -> std::vector<float> {
    const auto pass = [](const std::vector<float>& from, std::size_t stride) static {
        return std::views::indices(from.size()) | std::views::transform([&, stride](std::size_t at) {
            constexpr std::size_t taps = 5U;
            return std::ranges::fold_left(std::views::indices(taps), 0.0F, [&](float sum, std::size_t tap) { return sum + from[(at + tap * stride) % from.size()] / float(taps); });
        }) | std::ranges::to<std::vector>();
    };
    return pass(pass(values, 1U), side);
}

// --- [FIXTURES] ------------------------------------------------------------------------

auto drawn(std::size_t x, std::size_t y, std::uint32_t seed) -> float {
    const auto mixed = [](std::uint32_t word) static {
        word = (word ^ (word >> 16U)) * 0x21F0AAADU;
        word = (word ^ (word >> 15U)) * 0x735A2D97U;
        return word ^ (word >> 15U);
    };
    return static_cast<float>(mixed(mixed(mixed(seed) + static_cast<std::uint32_t>(x)) + static_cast<std::uint32_t>(y)) >> 8U) * 0x1p-24F;
}

auto clouds(std::size_t x, std::size_t y, std::size_t cell, std::uint32_t seed) -> float {
    const auto eased = [cell](std::size_t at) {
        const float t = static_cast<float>(at % cell) / static_cast<float>(cell);
        return t * t * (3.0F - 2.0F * t);
    };
    const auto row = [&](std::size_t down) { return std::lerp(drawn(x / cell, y / cell + down, seed), drawn(x / cell + 1U, y / cell + down, seed), eased(x)); };
    return std::lerp(row(0U), row(1U), eased(y)) - 0.5F;
}

auto wall(std::uint32_t seed) -> Window {
    constexpr std::size_t length = 96U;
    constexpr std::size_t course = 32U;
    constexpr std::size_t joint = 4U;
    const auto pixel = [seed](std::size_t at) {
        const std::size_t x = at % side + (at / side / course % 2U) * length / 2U;
        const std::size_t y = at / side;
        const bool face = x % length >= joint && y % course >= joint;
        const float grit = drawn(x, y, seed + 1U) - 0.5F;
        const auto gloss = [&](float mean) { return std::clamp(mean + 0.25F * clouds(x, y, 24U, seed + 3U), 0.0F, 1.0F); };
        const auto brick = [&] {
            const float tone = drawn(x / length, y / course, seed) - 0.5F;
            const float shade = 0.32F * (1.0F + 0.35F * tone + 0.25F * grit + 0.5F * clouds(x, y, 64U, seed + 2U));
            const float level = 0.004F * (1.0F + tone * (drawn(x / length, y / course, seed + 4U) - 0.5F)) + 0.0006F * clouds(x, y, 12U, seed + 5U);
            return std::pair{std::array{shade, shade * 0.45F, shade * 0.32F, gloss(0.7F)}, level};
        };
        const auto mortar = 0.5F * (1.0F + 0.2F * grit);
        return face ? brick() : std::pair{std::array{mortar, mortar * 0.95F, mortar * 0.85F, gloss(0.9F)}, 0.0F};
    };
    const auto pixels = std::views::indices(side * side) | std::views::transform(pixel) | std::ranges::to<std::vector>();
    return {.texel = texel, .side = side, .color = pixels | std::views::keys | std::ranges::to<std::vector>(), .height = pixels | std::views::values | std::ranges::to<std::vector>()};
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("each measure ranks a surface above the same surface with one thing wrong", "[materials]") {
    const auto measured = [](const Window& window) static { return test::appearance::measured(std::span{&window, 1U}); };
    const auto reference = measured(wall(1U));
    const auto original = wall(1001U);
    const auto another = test::appearance::differences(reference, measured(original));
    const auto compare = [&](std::string_view name, Measure measure, const Window& changed) {
        const auto found = test::appearance::differences(reference, measured(changed));
        const auto at = static_cast<std::size_t>(std::to_underlying(measure));
        CAPTURE(name, another[at], found[at], another.distance(), found.distance());
        CHECK(found[at] > 2.0F * another[at] + 0.1F);
        CHECK(found.distance() > another.distance());
    };
    const auto recolored = [&](auto change) {
        auto colors = std::views::zip_transform(change, original.color, std::views::indices(original.color.size()));
        return Window{.texel = texel, .side = side, .color = colors | std::ranges::to<std::vector>(), .height = original.height};
    };
    const auto rearranged = [&](auto from) { return Window{.texel = texel, .side = side, .color = moved(original.color, from), .height = moved(original.height, from)}; };
    const auto reshaped = [&](std::vector<float> levels) { return Window{.texel = texel, .side = side, .color = original.color, .height = std::move(levels)}; };
    const auto scaled = [&](float by) { return reshaped(original.height | std::views::transform([by](float level) { return by * level; }) | std::ranges::to<std::vector>()); };

    compare("browner", Measure::color, recolored([](const auto& color, std::size_t) static { return std::array{1.12F * color[0], 0.95F * color[1], 0.72F * color[2], color[3]}; }));
    compare("glossier", Measure::gloss, recolored([](const auto& color, std::size_t) static { return std::array{color[0], color[1], color[2], 0.7F * color[3]}; }));
    compare("more contrast", Measure::contrast, recolored([](const auto& color, std::size_t) static {
        const auto stretched = [](float value, float mean) static { return std::max(0.0F, mean + 1.8F * (value - mean)); };
        return std::array{stretched(color[0], 0.34F), stretched(color[1], 0.2F), stretched(color[2], 0.15F), color[3]};
    }));
    compare("one gloss everywhere", Measure::sheen, recolored([](const auto& color, std::size_t) static { return std::array{color[0], color[1], color[2], 0.73F}; }));
    compare("tinted noise", Measure::edges, recolored([](const auto& color, std::size_t at) static {
        const float tone = 1.0F + 0.9F * (clouds(at % side, at / side, 64U, 7U) + 0.6F * clouds(at % side, at / side, 24U, 8U) + 0.4F * clouds(at % side, at / side, 8U, 9U));
        return std::array{0.34F * tone, 0.18F * tone, 0.14F * tone, color[3]};
    }));
    compare("turned", Measure::direction, rearranged([](std::size_t at) static { return at % side * side + at / side; }));
    compare("three times the relief", Measure::relief, scaled(3.0F));
    compare("melted relief", Measure::relief, reshaped(softened(softened(original.height))));
    compare("relief upside down", Measure::form, scaled(-1.0F));
    compare("relief beside its color", Measure::agreement, reshaped(moved(original.height, [](std::size_t at) static { return (at + side * side / 2U + side / 3U) % (side * side); })));
    compare("one patch repeated", Measure::repetition, rearranged([](std::size_t at) static { return at / side % 128U * side + at % side % 128U; }));
    compare("gloss drawn from color", Measure::independence, recolored([](const auto& color, std::size_t) static {
        return std::array{color[0], color[1], color[2], std::clamp(1.0F - 0.9F * luminance(color), 0.0F, 1.0F)};
    }));
}

TEST_CASE("a material is nearer its own reference than most other substances are", "[native][materials]") {
    [[clang::no_destroy]] static const auto references = test::appearance::read_references(MATERIAL_REFERENCES);
    REQUIRE(references);
    [[clang::no_destroy]] static const auto library = test::metal::checked(test::material::Library::open());
    const auto family = [](std::string_view name) static { return name.substr(0U, name.find('/')); };
    std::ranges::for_each(references->pairings, [&](const auto& pairing) {
        const auto& [name, looks] = pairing;
        DYNAMIC_SECTION(name) {
            const auto reference = references->reference(name);
            CAPTURE(name, looks.look);
            REQUIRE(reference);
            const auto made = test::metal::checked(library.appearance(name));
            const float ours = test::appearance::differences(*reference, made).distance();
            auto others = references->surfaces | std::views::filter([&](const auto& held) { return family(held.first) != family(looks.look); }) | std::views::transform([&](const auto& held) {
                return test::appearance::differences(*reference, test::appearance::trusted(held.second, held.second)).distance();
            }) | std::ranges::to<std::vector>();
            REQUIRE_FALSE(others.empty());
            const auto quarter = others.begin() + std::ranges::ssize(others) / 4;
            std::ranges::nth_element(others, quarter);
            CAPTURE(ours, made.roughness_from_color, made.height_from_color);
            CHECK(ours < *quarter);
            CHECK_FALSE(made.roughness_from_color > 0.9F);
            CHECK_FALSE(made.height_from_color > 0.9F);
        }
    });
}

}
