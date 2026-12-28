#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <cmath>
#include <cstdint>

extern "C" {
#include "graphics/imaging/film/frame.h"
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Film shows one frame for the whole of its time, forward, backward and before the start", "[film]") {
    const auto [rate, frames, index] = GENERATE(table<float, double, std::int32_t>(
        {{24.0F, 100'000.0, 100'000}, {24.0F, 100'000.9, 100'000}, {24.0F, -0.5, -1}, {-24.0F, 0.9, 0}, {-24.0F, 1.0, -1}, {-18.0F, 100'000.5, -100'000}, {-24.0F, -0.5, 1}}));
    CAPTURE(rate, frames);
    CHECK(film_frame_index({.rate = rate}, frames / std::abs(double{rate})) == index);
}
