#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <array>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <span>
#include <vector>

#include "metal/image.hpp"

extern "C" {
#include "graphics/imaging/masks/selection.h"
}

namespace imaging {
namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto selected(const Image& image, std::span<const std::array<float, 4>> samples, std::span<const Selection_term> terms) -> std::vector<std::array<float, 4>> {
    const Selection header{.terms = static_cast<std::uint32_t>(terms.size()), .reserved = {}};
    const auto records = terms | std::views::transform([](const Selection_term& term) static { return Instruction<Selection_term>{.parameters = term}; }) | std::ranges::to<std::vector>();
    const auto bytes = std::views::concat(std::as_bytes(std::span{&header, 1UZ}), std::as_bytes(std::span{records})) | std::ranges::to<std::vector>();
    return image.pass("imaging_selection", {image.plane(samples, samples.size())}, {checked(image.gpu.upload(bytes))});
}

constexpr auto hue_term(float low, float high, Selection_join join = selection_join_start) -> Selection_term {
    return {
        .key = {.picture = {}, .measure = selection_measure_hue, .answer = selection_answer_window, .low = low, .high = high, .softness = 0, .axis = {}},
        .join = join,
        .from = 0,
        .earlier = 0,
        .share = 1,
        .inverted = 0,
        .place = selection_place_canvas
    };
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A window on hue covers the primaries inside it and every hue across a full turn", "[gpu][color]") {
    const auto [low, high, kept] =
        GENERATE(table<float, float, std::array<float, hue_wheel.size()>>({{0.0F, 1.0F, {1, 1, 1, 1, 1, 1}}, {0.25F, 0.75F, {0, 0, 1, 1, 1, 0}}, {0.75F, 1.25F, {1, 1, 0, 0, 0, 1}}}));
    CAPTURE(low, high);
    with_image(hue_wheel.size(), 1, [&](const Image& image) {
        image.each_pixel(selected(image, hue_wheel, std::array{hue_term(low, high)}), [&](NSUInteger sector, NSUInteger, const auto& coverage) {
            CAPTURE(sector);
            CHECK(coverage == std::array{kept[sector], kept[sector], kept[sector], 1.0F});
        });
    });
}

TEST_CASE("Two masks each keep their own holdout when a third term joins their results by name", "[gpu][color]") {
    constexpr std::array<float, hue_wheel.size()> kept{1, 0, 1, 1, 0, 1};
    auto both = hue_term(0, 0, selection_join_add);
    both.key.measure = selection_measure_value;
    both.key.answer = selection_answer_value;
    both.from = 2;
    both.earlier = 4;
    const std::array terms{hue_term(-0.2F, 0.4F), hue_term(0.1F, 0.2F, selection_join_exclude), hue_term(0.45F, 0.9F), hue_term(0.6F, 0.7F, selection_join_exclude), both};
    with_image(hue_wheel.size(), 1, [&](const Image& image) {
        image.each_pixel(selected(image, hue_wheel, terms), [&](NSUInteger sector, NSUInteger, const auto& coverage) {
            CAPTURE(sector);
            CHECK(coverage[0] == kept[sector]);
        });
    });
}

}
