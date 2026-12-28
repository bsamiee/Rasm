#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <ranges>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "materials/appearance.hpp"
#include "materials/bakery.hpp"
#include "materials/photograph.hpp"
#include "metal/compute_harness.hpp"

namespace material {

namespace {

using test::appearance::Appearance;
using test::appearance::Measure;
using test::appearance::Window;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::size_t side = 512U;
constexpr int texel = -9;

// --- [TYPES] ---------------------------------------------------------------------------

struct Worse {
    std::string_view name;
    Measure measure;
    std::function<Window(Window)> spoil;
};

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
        const float tone = drawn(x / length, y / course, seed) - 0.5F;
        const float grit = drawn(x, y, seed + 1U) - 0.5F;
        const float stain = clouds(x, y, 64U, seed + 2U);
        const float shade = face ? 0.32F * (1.0F + 0.35F * tone + 0.25F * grit + 0.5F * stain) : 0.5F * (1.0F + 0.2F * grit);
        const float gloss = std::clamp((face ? 0.7F : 0.9F) + 0.25F * clouds(x, y, 24U, seed + 3U), 0.0F, 1.0F);
        const float level = face ? 0.004F * (1.0F + tone * (drawn(x / length, y / course, seed + 4U) - 0.5F)) + 0.0006F * clouds(x, y, 12U, seed + 5U) : 0.0F;
        return std::pair{std::array{shade, shade * (face ? 0.45F : 0.95F), shade * (face ? 0.32F : 0.85F), gloss}, level};
    };
    const auto pixels = std::views::indices(side * side) | std::views::transform(pixel) | std::ranges::to<std::vector>();
    return {.texel = texel, .side = side, .color = pixels | std::views::keys | std::ranges::to<std::vector>(), .height = pixels | std::views::values | std::ranges::to<std::vector>()};
}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto recolored(Window window, auto change) -> Window {
    std::ranges::for_each(std::views::indices(window.color.size()), [&](std::size_t at) { window.color[at] = change(window.color[at], at); });
    return window;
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

auto moved(const auto& values, auto from) {
    return std::views::indices(values.size()) | std::views::transform([&](std::size_t at) { return values[from(at)]; }) | std::ranges::to<std::vector>();
}

auto luminance(const std::array<float, 4>& color) -> float { return 0.2126F * color[0] + 0.7152F * color[1] + 0.0722F * color[2]; }

auto rearranged(const Window& window, auto from) -> Window { return {.texel = window.texel, .side = window.side, .color = moved(window.color, from), .height = moved(window.height, from)}; }

auto reshaped(Window window, auto change) -> Window {
    window.height = change(window.height);
    return window;
}

auto scaled(float by) {
    return [by](const std::vector<float>& levels) { return levels | std::views::transform([by](float level) { return by * level; }) | std::ranges::to<std::vector>(); };
}

auto spoiled() -> std::vector<Worse> {
    const auto each = [](auto change) static { return [change](Window window) { return recolored(std::move(window), [change](std::array<float, 4> color, std::size_t) { return change(color); }); }; };
    return {
        {.name = "browner", .measure = Measure::color, .spoil = each([](std::array<float, 4> color) static { return std::array{1.12F * color[0], 0.95F * color[1], 0.72F * color[2], color[3]}; })},
        {.name = "glossier", .measure = Measure::gloss, .spoil = each([](std::array<float, 4> color) static { return std::array{color[0], color[1], color[2], 0.7F * color[3]}; })},
        {.name = "more contrast", .measure = Measure::contrast, .spoil = each([](std::array<float, 4> color) static {
             const auto stretched = [](float value, float mean) static { return std::max(0.0F, mean + 1.8F * (value - mean)); };
             return std::array{stretched(color[0], 0.34F), stretched(color[1], 0.2F), stretched(color[2], 0.15F), color[3]};
         })},
        {.name = "one gloss everywhere", .measure = Measure::sheen, .spoil = each([](std::array<float, 4> color) static { return std::array{color[0], color[1], color[2], 0.73F}; })},
        {.name = "tinted noise",
            .measure = Measure::edges,
            .spoil =
                [](Window window) static {
                    return recolored(std::move(window), [](std::array<float, 4> color, std::size_t at) static {
                        const float tone = 1.0F + 0.9F * (clouds(at % side, at / side, 64U, 7U) + 0.6F * clouds(at % side, at / side, 24U, 8U) + 0.4F * clouds(at % side, at / side, 8U, 9U));
                        return std::array{0.34F * tone, 0.18F * tone, 0.14F * tone, color[3]};
                    });
                }},
        {.name = "turned", .measure = Measure::direction, .spoil = [](const Window& window) static { return rearranged(window, [](std::size_t at) static { return at % side * side + at / side; }); }},
        {.name = "three times the relief", .measure = Measure::relief, .spoil = [](Window window) static { return reshaped(std::move(window), scaled(3.0F)); }},
        {.name = "melted relief",
            .measure = Measure::relief,
            .spoil = [](Window window) static { return reshaped(std::move(window), [](const std::vector<float>& levels) static { return softened(softened(levels)); }); }},
        {.name = "relief upside down", .measure = Measure::form, .spoil = [](Window window) static { return reshaped(std::move(window), scaled(-1.0F)); }},
        {.name = "relief beside its color",
            .measure = Measure::agreement,
            .spoil =
                [](Window window) static {
                    return reshaped(std::move(window),
                        [](const std::vector<float>& levels) static { return moved(levels, [](std::size_t at) static { return (at + side * side / 2U + side / 3U) % (side * side); }); });
                }},
        {.name = "one patch repeated",
            .measure = Measure::repetition,
            .spoil = [](const Window& window) static { return rearranged(window, [](std::size_t at) static { return at / side % 128U * side + at % side % 128U; }); }},
        {.name = "gloss drawn from color", .measure = Measure::independence, .spoil = each([](std::array<float, 4> color) static {
             return std::array{color[0], color[1], color[2], std::clamp(1.0F - 0.9F * luminance(color), 0.0F, 1.0F)};
         })}
    };
}

auto of(const Window& window) -> Appearance { return test::appearance::measured(std::array{window}); }

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("each measure ranks a surface above the same surface with one thing wrong", "[materials]") {
    const auto reference = of(wall(1U));
    const auto another = test::appearance::differences(reference, of(wall(1001U)));
    std::ranges::for_each(spoiled(), [&](const Worse& worse) {
        const auto found = test::appearance::differences(reference, of(worse.spoil(wall(1001U))));
        const auto at = static_cast<std::size_t>(std::to_underlying(worse.measure));
        CAPTURE(worse.name, another[at], found[at], test::appearance::distance(another), test::appearance::distance(found));
        CHECK(found[at] > 2.0F * another[at] + 0.1F);
        CHECK(test::appearance::distance(found) > test::appearance::distance(another));
    });
}

TEST_CASE("a material is nearer its own reference than most other substances are", "[native][materials]") {
    [[clang::no_destroy]] static const auto references = test::appearance::read_references(MATERIAL_REFERENCES);
    REQUIRE(references);
    [[clang::no_destroy]] static const auto bakery = test::metal::checked(test::material::Bakery::open());
    const auto family = [](std::string_view name) static { return name.substr(0U, name.find('/')); };
    std::ranges::for_each(references->pairings, [&](const auto& pairing) {
        const auto& [name, looks] = pairing;
        DYNAMIC_SECTION(name) {
            const auto reference = references->reference(name);
            CAPTURE(name, looks.look);
            REQUIRE(reference);
            const auto made = test::metal::checked(bakery.chain(name).and_then([&](const std::vector<test::material::Formed>& chain) { return bakery.appearance(chain); }));
            const float ours = test::appearance::distance(test::appearance::differences(*reference, made));
            auto others = references->surfaces | std::views::filter([&](const auto& held) { return family(held.first) != family(looks.look); }) | std::views::transform([&](const auto& held) {
                return test::appearance::distance(test::appearance::differences(*reference, test::appearance::trusted(held.second, held.second)));
            }) | std::ranges::to<std::vector>();
            std::ranges::sort(others);
            REQUIRE_FALSE(others.empty());
            CAPTURE(ours, made.roughness_from_color, made.height_from_color);
            CHECK(ours < others[others.size() / 4U]);
            CHECK_FALSE(made.roughness_from_color > 0.9F);
            CHECK_FALSE(made.height_from_color > 0.9F);
        }
    });
}

}
