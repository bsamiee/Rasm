#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <ranges>
#include <string>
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

constexpr std::array white{1.0F, 1.0F, 1.0F, 1.0F};

constexpr auto frame_of(const Image& image, float pixel, float pitch, std::int32_t index = 0) -> Film_frame {
    const auto across = pixel * static_cast<float>(image.extent.width);
    const auto down = pixel * static_cast<float>(image.extent.height);
    return {.gauge = {.picture = {across, down}, .pitch = pitch, .travel = 0.0F, .rate = 24.0F}, .stage = film_stage_code_print, .index = index, .reel = 3U, .pixel = pixel, .origin = {}};
}

auto damage_of(Film_marking marking) -> Film_damage { return {.marking = marking, .depths = film_dye_depths(film_stock_vision_2383), .pictured = 1U}; }

template <typename Record, std::size_t Count>
auto drawn(const Image& image, std::string entry, Record record, Film_frame frame, const std::array<Film_marks, Count>& marks) -> std::vector<std::array<float, 4>> {
    record.marking.frame = frame;
    record.marking.marks = Count;
    return image.pass(std::move(entry), {image.solid(white, image.extent.width, image.extent.height)}, {image.uniform(Marked{record, marks})});
}

auto worn(const Image& image, Film_frame frame, const Film_marks& marks, float amount = 1.0F) -> std::vector<std::array<float, 4>> {
    return drawn(image, "imaging_film_damage", damage_of({.amount = amount}), frame, std::array{marks});
}

auto shaded(const std::vector<std::array<float, 4>>& pixels, std::size_t width, std::size_t row) -> bool {
    return std::ranges::all_of(pixels | std::views::drop(row * width) | std::views::take(width), [](const auto& pixel) static { return pixel[1] < 0.9F; });
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A larger amount of dust leaves every mark in its place and adds more", "[gpu][film]") {
    with_image(96, 64, [](const Image& image) static {
        auto dust = film_marks_dust;
        dust.size = 60.0F;
        const auto frame = frame_of(image, 40.0F, 2600.0F);
        const auto fewer = worn(image, frame, dust, 0.9F);
        const auto more = worn(image, frame, dust, 1.1F);
        CHECK(std::ranges::all_of(std::views::zip(fewer, more), [](const auto& pair) static { return std::get<1>(pair)[1] <= std::get<0>(pair)[1] + 1e-4F; }));
        CHECK(more != fewer);
    });
}

TEST_CASE("A preview at half the size holds the same marks", "[gpu][film]") {
    constexpr std::size_t width = 64;
    constexpr std::size_t height = 48;
    Film_marks chips{.shape = film_mark_code_particle, .density = 30.0F, .size = 400.0F, .opacity = 6.0F};
    const auto half = with_image(width, height, [&](const Image& image) { return worn(image, frame_of(image, 200.0F, 9600.0F), chips); });
    const auto whole = with_image(2U * width, 2U * height, [&](const Image& image) { return worn(image, frame_of(image, 100.0F, 9600.0F), chips); });
    const auto apart = std::ranges::fold_left(std::views::indices(width * height), 0.0F, [&](float sum, std::size_t at) {
        const std::size_t first = 2U * (at / width) * 2U * width + 2U * (at % width);
        const float mean = 0.25F * (whole[first][1] + whole[first + 1U][1] + whole[first + 2U * width][1] + whole[first + 2U * width + 1U][1]);
        return sum + std::abs(half[at][1] - mean);
    });
    CHECK(apart / static_cast<float>(width * height) < 0.02F);
}

TEST_CASE("Marks of the strip move by one pitch a frame and marks of the gate stay", "[gpu][film]") {
    constexpr std::size_t width = 64;
    constexpr std::size_t height = 64;
    constexpr std::size_t step = 16;
    constexpr float pixel = 50.0F;
    const Film_marks strip{.shape = film_mark_code_particle, .density = 60.0F, .size = 250.0F, .opacity = 2.0F};
    auto gate = strip;
    gate.place = film_place_code_gate;
    const std::int32_t first = GENERATE(-3, 0, 100000);
    CAPTURE(first);
    with_image(width, height, [&](const Image& image) {
        const auto shown = [&](std::int32_t index) { return frame_of(image, pixel, pixel * static_cast<float>(step), index); };
        const auto before = worn(image, shown(first), strip);
        const auto after = worn(image, shown(first + 1), strip);
        CHECK(std::ranges::all_of(
            std::views::zip(before | std::views::drop(step * width), after), [](const auto& pair) static { return std::abs(std::get<0>(pair)[1] - std::get<1>(pair)[1]) < 1e-3F; }));
        CHECK(std::ranges::any_of(before, [](const auto& seen) static { return seen[1] < 0.5F; }));
        const auto still = Film_gate{.marking = {.amount = 1.0F}, .opening = 2.0F, .focal_length = 5.0e+4F};
        CHECK(drawn(image, "imaging_film_gate", still, shown(first), std::array{gate}) == drawn(image, "imaging_film_gate", still, shown(first + 1), std::array{gate}));
    });
}

TEST_CASE("A splice lies on the line between two frames and shows in both", "[gpu][film]") {
    constexpr std::size_t side = 32;
    with_image(side, side, [](const Image& image) static {
        auto splice = film_marks_splice;
        splice.span.first = 2;
        const auto shown = [&](std::int32_t index) { return worn(image, frame_of(image, 100.0F, 3200.0F, index), splice); };
        const auto last = shown(1);
        const auto next = shown(2);
        CHECK(shaded(last, side, side - 1U));
        CHECK_FALSE(shaded(last, side, 0U));
        CHECK(shaded(next, side, 0U));
        CHECK_FALSE(shaded(next, side, side - 1U));
        CHECK_FALSE(shaded(next, side, side / 2U));
    });
}

TEST_CASE("A scratch cut at each pull of the film bends alike in every frame, and a free one runs on without repeating", "[gpu][film]") {
    constexpr std::size_t side = 64;
    with_image(side, side, [](const Image& image) static {
        Film_marks scratch{.shape = film_mark_code_stroke, .width = 60.0F, .wander = 200.0F, .pace = 60.0F, .opacity = 3.0F, .interval = 1.0F};
        const auto shown = [&](std::int32_t index) { return worn(image, frame_of(image, 20.0F, 1280.0F, index), scratch); };
        const auto differ = [](const auto& pair) static { return std::abs(std::get<0>(pair)[1] - std::get<1>(pair)[1]) > 1e-2F; };
        CHECK(std::ranges::none_of(std::views::zip(shown(5), shown(9)), differ));
        scratch.interval = 0.0F;
        const auto later = shown(9);
        CHECK(std::ranges::any_of(later, [](const auto& seen) static { return seen[1] < 0.1F; }));
        CHECK(std::ranges::any_of(std::views::zip(shown(5), later), differ));
    });
}

TEST_CASE("An opaque line over half of a pixel lets half of its light through", "[gpu][film]") {
    with_image(8, 8, [](const Image& image) static {
        const Film_marks line{.shape = film_mark_code_stroke, .size = 1.0e+5F, .width = 50.0F, .opacity = 6.0F, .across = 50.0F};
        image.each_pixel(worn(image, frame_of(image, 100.0F, 800.0F), line), [](NSUInteger x, NSUInteger y, const auto& seen) static {
            CAPTURE(x, y);
            CHECK_THAT(double(seen[1]), Catch::Matchers::WithinAbs(x == 4U ? 0.5 : 1.0, 1e-3));
        });
    });
}

TEST_CASE("Dust on a negative prints white and dust on a print dark", "[gpu][film]") {
    with_image(8, 8, [](const Image& image) static {
        const Film_marks speck{.shape = film_mark_code_stroke, .size = 1.0e+5F, .width = 400.0F, .opacity = 2.0F};
        const auto seen = [&](film_stage_code stage) {
            auto frame = frame_of(image, 100.0F, 800.0F);
            frame.stage = stage;
            const auto damage = damage_of({.frame = frame, .amount = 1.0F, .marks = 1U});
            return image.pass("imaging_film_damage", {image.solid({0.18F, 0.18F, 0.18F, 1.0F}, 8, 8)}, {image.uniform(Marked<Film_damage, 1>{damage, {speck}})})[36][1];
        };
        CHECK(seen(film_stage_code_camera) > 0.9F);
        CHECK(seen(film_stage_code_print) < 0.01F);
    });
}

TEST_CASE("A cut through every layer of a black print lets the whole lamp through", "[gpu][film]") {
    with_image(8, 8, [](const Image& image) static {
        const Film_marks cut{.shape = film_mark_code_stroke, .size = 1.0e+5F, .width = 400.0F, .depth = 1.0e+4F};
        const auto damage = damage_of({.frame = frame_of(image, 100.0F, 800.0F), .amount = 1.0F, .marks = 1U});
        const auto seen = image.pass("imaging_film_damage", {image.solid({0.0F, 0.0F, 0.0F, 1.0F}, 8, 8)}, {image.uniform(Marked<Film_damage, 1>{damage, {cut}})});
        CHECK_THAT(double(seen[36][1]), Catch::Matchers::WithinAbs(1.0, 1e-2));
        CHECK_THAT(double(seen[32][1]), Catch::Matchers::WithinAbs(0.0, 1e-6));
    });
}

TEST_CASE("A film that slipped by half a frame shows the line between frames and the next frame below it", "[gpu][film]") {
    constexpr std::size_t height = 40;
    with_image(4, height, [](const Image& image) static {
        const Film_gate gate{.marking = {.frame = frame_of(image, 100.0F, 5000.0F, 3)}, .opening = 1.0F, .slip = {.frame = 3, .distance = 0.5F}, .focal_length = 5.0e+4F};
        image.each_pixel(image.pass("imaging_film_gate", {image.solid(white, 4, height)}, {image.uniform(gate)}), [](NSUInteger x, NSUInteger y, const auto& seen) static {
            CAPTURE(x, y);
            CHECK_THAT(double(seen[1]), Catch::Matchers::WithinAbs(y >= height / 2U - 5U && y < height / 2U + 5U ? 0.0 : 1.0, 1e-3));
        });
    });
}

TEST_CASE("Light through the base reaches red first, stays in the camera and moves with the strip it fogged", "[gpu][film]") {
    constexpr std::size_t side = 32;
    constexpr std::size_t step = 8;
    with_image(side, side, [](const Image& image) static {
        const auto place = GENERATE(film_place_code_strip, film_place_code_gate);
        CAPTURE(place);
        const auto exposed = [&](std::int32_t index) {
            auto leak = light_leak_camera_back;
            leak.frame = frame_of(image, 100.0F, 800.0F, index);
            leak.place = place;
            leak.scatter = 0.0F;
            leak.width = 900.0F;
            leak.distance = 200.0F;
            leak.drift = 0.0F;
            leak.flicker = 0.0F;
            return image.pass("imaging_light_leak", {}, {image.uniform(leak), image.uniform(std::uint32_t{1})});
        };
        const auto before = exposed(1);
        const auto after = exposed(2);
        const std::size_t moved = place == film_place_code_strip ? step * side : 0U;
        CHECK(std::ranges::all_of(before, [](const auto& layers) static { return layers[0] >= layers[1] && layers[1] >= layers[2]; }));
        CHECK(std::ranges::any_of(before, [](const auto& layers) static { return layers[0] > 1.0F; }));
        CHECK(std::ranges::all_of(std::views::zip(before | std::views::drop(moved), after), [](const auto& pair) static { return std::abs(std::get<0>(pair)[0] - std::get<1>(pair)[0]) < 1e-2F; }));
    });
}

}
