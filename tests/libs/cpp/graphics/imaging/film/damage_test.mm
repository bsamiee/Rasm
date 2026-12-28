#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <string>
#include <utility>
#include <vector>

#include "metal/image.hpp"

extern "C" {
#include "graphics/imaging/film/damage.h"
#include "graphics/imaging/film/frame.h"
#include "graphics/imaging/film/light_leaks.h"
#include "graphics/imaging/film/presets.h"
#include "graphics/imaging/film/stocks.h"
}

namespace imaging {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Record, std::size_t Count>
struct Marked {
    Record record;
    std::array<Film_marks, Count> marks;
};

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto frame_of(const Image& image, float pixel, float pitch, std::int32_t index = 0) -> Film_frame {
    const auto across = pixel * static_cast<float>(image.extent.width);
    const auto down = pixel * static_cast<float>(image.extent.height);
    return {.gauge = {.picture = {across, down}, .pitch = pitch, .travel = 0.0F, .rate = 24.0F}, .stage = film_stage_code_print, .index = index, .reel = 3U, .pixel = pixel, .origin = {}};
}

template <typename Record, std::size_t Count>
auto drawn(const Image& image, std::string entry, Record record, const Film_frame& frame, const std::array<Film_marks, Count>& marks, float light = 1.0F) -> std::vector<std::array<float, 4>> {
    record.marking.frame = frame;
    record.marking.amount = 1.0F;
    record.marking.marks = Count;
    return image.pass(std::move(entry), {image.solid({light, light, light, 1.0F}, image.extent.width, image.extent.height)}, {image.uniform(Marked{record, marks})});
}

template <std::size_t Count>
auto worn(const Image& image, const Film_frame& frame, const std::array<Film_marks, Count>& marks, float light = 1.0F) -> std::vector<std::array<float, 4>> {
    return drawn(image, "imaging_film_damage", Film_damage{.depths = film_dye_depths(film_stock_vision_2383), .pictured = 1U}, frame, marks, light);
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Marks of the strip move by one pitch a frame, up or sideways, and marks of the gate stay", "[gpu][film]") {
    static constexpr std::size_t side = 64;
    static constexpr std::size_t step = 16;
    const auto first = GENERATE(-3, 0, 100'000);
    const auto [travel, moved] = GENERATE(table<float, std::size_t>({{0.0F, step * side}, {1.5707964F, step}}));
    CAPTURE(first, travel);
    with_image(side, side, [&](const Image& image) {
        const auto shown = [&](std::int32_t index) {
            auto frame = frame_of(image, 50.0F, 50.0F * step, index);
            frame.gauge.travel = travel;
            return frame;
        };
        const Film_marks scattered{.shape = film_mark_code_particle, .density = 60.0F, .size = 250.0F, .opacity = 2.0F};
        const auto before = worn(image, shown(first), std::array{scattered});
        const auto after = worn(image, shown(first + 1), std::array{scattered});
        const auto marked = [](const std::array<float, 4>& seen) static { return seen[1] < 0.5F; };
        CHECK(std::ranges::any_of(before, marked));
        CHECK(
            std::ranges::all_of(std::views::indices(side * side - moved), [&](std::size_t at) { return at % side + moved % side >= side || std::abs(before[at + moved][1] - after[at][1]) < 1e-3F; }));
        auto dirt = scattered;
        dirt.place = film_place_code_gate;
        const Film_gate gate{.opening = 2.0F, .focal_length = 5.0e+4F};
        const auto still = drawn(image, "imaging_film_gate", gate, shown(first), std::array{dirt});
        CHECK(std::ranges::any_of(still, marked));
        CHECK(drawn(image, "imaging_film_gate", gate, shown(first + 1), std::array{dirt}) == still);
    });
}

TEST_CASE("A preview at half the size holds the same marks", "[gpu][film]") {
    constexpr std::size_t width = 64;
    constexpr std::size_t height = 48;
    const std::array chips{Film_marks{.shape = film_mark_code_particle, .density = 30.0F, .size = 400.0F, .opacity = 6.0F}};
    const auto half = with_image(width, height, [&](const Image& image) { return worn(image, frame_of(image, 200.0F, 9600.0F), chips); });
    const auto whole = with_image(2U * width, 2U * height, [&](const Image& image) { return worn(image, frame_of(image, 100.0F, 9600.0F), chips); });
    const auto apart = std::ranges::fold_left(std::views::indices(width * height), 0.0F, [&](float sum, std::size_t at) {
        const std::size_t first = 2U * (at / width) * 2U * width + 2U * (at % width);
        const float mean = 0.25F * (whole[first][1] + whole[first + 1U][1] + whole[first + 2U * width][1] + whole[first + 2U * width + 1U][1]);
        return sum + std::abs(half[at][1] - mean);
    });
    CHECK(apart / static_cast<float>(width * height) < 0.02F);
}

TEST_CASE("A scratch cut at each pull of the film bends alike in every frame, and a free one runs on without repeating", "[gpu][film]") {
    with_image(64, 64, [](const Image& image) static {
        Film_marks scratch{.shape = film_mark_code_stroke, .width = 60.0F, .wander = 200.0F, .pace = 60.0F, .opacity = 3.0F, .interval = 1.0F};
        const auto shown = [&](std::int32_t index) { return worn(image, frame_of(image, 20.0F, 1280.0F, index), std::array{scratch}); };
        const auto differ = [](const auto& pair) static { return std::abs(std::get<0>(pair)[1] - std::get<1>(pair)[1]) > 1e-2F; };
        CHECK(std::ranges::none_of(std::views::zip(shown(5), shown(9)), differ));
        scratch.interval = 0.0F;
        const auto later = shown(9);
        CHECK(std::ranges::any_of(later, [](const auto& seen) static { return seen[1] < 0.1F; }));
        CHECK(std::ranges::any_of(std::views::zip(shown(5), later), differ));
    });
}

TEST_CASE("A cut through every layer of a black print lets the lamp through by the share of a pixel it opens", "[gpu][film]") {
    with_image(8, 8, [](const Image& image) static {
        const std::array cut{Film_marks{.shape = film_mark_code_stroke, .size = 1.0e+5F, .width = 150.0F, .depth = 1.0e+4F, .across = 75.0F}};
        image.each_pixel(worn(image, frame_of(image, 100.0F, 800.0F), cut, 0.0F), [](NSUInteger x, NSUInteger y, const auto& seen) static {
            CAPTURE(x, y);
            CHECK_THAT(double{seen[1]}, Catch::Matchers::WithinAbs(x == 4U ? 1.0 : x == 5U ? 0.5 : 0.0, 1e-2));
        });
    });
}

TEST_CASE("Dust on a negative prints white and dust on a print dark", "[gpu][film]") {
    with_image(8, 8, [](const Image& image) static {
        const std::array speck{Film_marks{.shape = film_mark_code_stroke, .size = 1.0e+5F, .width = 400.0F, .opacity = 2.0F}};
        const auto seen = [&](film_stage_code stage) {
            auto frame = frame_of(image, 100.0F, 800.0F);
            frame.stage = stage;
            return worn(image, frame, speck, 0.18F)[36][1];
        };
        CHECK(seen(film_stage_code_camera) > 0.9F);
        CHECK(seen(film_stage_code_print) < 0.01F);
    });
}

TEST_CASE("A gate moves its picture as far as a host is told, ten million frames down the reel and back", "[gpu][film]") {
    const auto [rate, index] = GENERATE(table<float, std::int32_t>({{23.976F, 10'000'003}, {-24.0F, -10'000'001}}));
    CAPTURE(rate, index);
    with_image(64, 64, [&](const Image& image) {
        constexpr float slope = 0.01F;
        Film_gate gate{.marking = {.frame = frame_of(image, 100.0F, 12800.0F, index)}, .opening = 2.0F, .weave = {400.0F, 400.0F}, .pace = 0.7F, .focal_length = 5.0e+4F};
        gate.marking.frame.gauge.rate = rate;
        const auto picture = image.plane(64, 64, [](NSUInteger x, NSUInteger y) static { return std::array{slope * static_cast<float>(x), slope * static_cast<float>(y), 0.0F, 1.0F}; });
        const auto seen = image.pass("imaging_film_gate", {picture}, {image.uniform(gate)})[32U * 64U + 32U];
        const auto told = imaging_film_gate_reach(gate);
        CHECK_THAT(100.0 * std::abs(32.0 - double{seen[0]} / double{slope}), Catch::Matchers::WithinAbs(double{told.x}, 2.0));
        CHECK_THAT(100.0 * std::abs(32.0 - double{seen[1]} / double{slope}), Catch::Matchers::WithinAbs(double{told.y}, 2.0));
        CHECK(std::hypot(told.x, told.y) > 10.0F);
    });
}

TEST_CASE("Light through the base reaches red first and moves with the strip it fogged", "[gpu][film]") {
    static constexpr std::size_t side = 32;
    with_image(side, side, [](const Image& image) static {
        const auto exposed = [&](std::int32_t index) {
            const Light_leak leak{
                .frame = frame_of(image, 100.0F, 800.0F, index),
                .place = film_place_code_strip,
                .color = {1.0F, 1.0F, 1.0F},
                .exposure = 24.0F,
                .back = 1U,
                .transmission = 0.3F,
                .width = 900.0F,
                .distance = 200.0F,
                .reach = 5600.0F,
                .openings = 1U
            };
            return image.pass("imaging_light_leak", {}, {image.uniform(leak), image.uniform(std::uint32_t{1})});
        };
        const auto before = exposed(1);
        const auto after = exposed(2);
        CHECK(std::ranges::any_of(before, [](const auto& layers) static { return layers[0] > 1.0F && layers[0] > 2.0F * layers[1] && layers[1] > 2.0F * layers[2]; }));
        CHECK(std::ranges::all_of(std::views::zip(before | std::views::drop(8U * side), after), [](const auto& pair) static { return std::abs(std::get<0>(pair)[0] - std::get<1>(pair)[0]) < 1e-2F; }));
    });
}

}
