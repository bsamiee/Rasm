#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <numbers>
#include <ranges>

#include "graphics/imaging/film/damage.h"
#include "graphics/imaging/film/frame.h"
#include "graphics/imaging/film/light_leaks.h"
#include "graphics/imaging/film/stocks.h"
#include "graphics/imaging/presets.h"
#include "metal/image.hxx"

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Marks of the strip move by one pitch a frame, up or sideways, before the first frame as after it", "[gpu][film]") {
    constexpr std::size_t side = 64UZ;
    static constexpr std::size_t step = 16UZ;
    constexpr float pixel = 50.0F;

    struct Marked {
        imaging_film_damage damage;
        imaging_film_marks marks;
    };

    const auto first = GENERATE(-3, 0, 100'000);
    const auto [travel, moved] = GENERATE(table<float, std::size_t>({{0.0F, step * side}, {std::numbers::pi_v<float> / 2.0F, step}}));
    CAPTURE(first, travel);
    with_image(side, side, [&](const Image& image) {
        const auto worn = [&](std::int32_t index) {
            const Marked record{
                .damage =
                    {.marking =
                            {.frame =
                                    {.gauge = {.picture = {pixel * side, pixel * side}, .pitch = pixel * step, .travel = travel, .rate = 24.0F},
                                        .stage = imaging_film_stage_kind_print,
                                        .index = index,
                                        .reel = 3U,
                                        .pixel = pixel},
                                .amount = 1.0F,
                                .marks = 1U},
                        .depths = imaging_film_dye_depths(imaging_film_stock_vision_2383),
                        .pictured = 1U},
                .marks = {.shape = imaging_film_mark_particle, .density = 60.0F, .size = 250.0F, .opacity = 2.0F}
            };
            return image.pass("imaging_film_damage", {image.solid({1.0F, 1.0F, 1.0F, 1.0F}, side, side), nil, nil}, {image.uniform(record)});
        };
        const auto before = worn(first);
        const auto after = worn(first + 1);
        CHECK(std::ranges::any_of(before, [](const auto& seen) static { return seen[1] < 0.5F; }));
        CHECK(
            std::ranges::all_of(std::views::indices(side * side - moved), [&](std::size_t at) { return at % side + moved % side >= side || std::abs(before[at + moved][1] - after[at][1]) < 1e-3F; }));
    });
}

}
