#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <limits>
#include <ranges>
#include <vector>

#include "dispatch.hpp"

extern "C" {
#include "graphics/shading/motion.h"
}

namespace {

using Catch::Matchers::WithinAbs;

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(shading::Probes, "A vector nobody trusts leaves the ones beside it alone", "[gpu][shading]") {
    const auto beside = GENERATE(std::array{-100.0F, 40.0F, 0.0F, 3.0F}, std::array{std::numeric_limits<float>::quiet_NaN(), 0.0F, 1.0F, 0.0F}, std::array{7.0F, 7.0F, -1.0F, 0.0F});
    CAPTURE(beside);
    const std::array texels{std::array{8.0F, -2.0F, 1.0F, 0.5F}, beside};
    const std::array places{packed_float2{0.5F, 0.5F}, packed_float2{1.0F, 0.5F}, packed_float2{1.5F, 0.5F}, packed_float2{2.5F, 0.5F}};
    const auto found = texture_probe<std::array<float, 4>>("motion_probe", places.size(), MTLSizeMake(2, 1, 1), texels, places);
    const std::array<std::array<float, 4>, 4> expected{{{8.0F, -2.0F, 1.0F, 0.5F}, {8.0F, -2.0F, 0.5F, 0.5F}, {}, {}}};
    std::ranges::for_each(std::views::indices(places.size() * 4UZ), [&](std::size_t lane) {
        CAPTURE(lane / 4UZ, lane % 4UZ);
        CHECK_THAT(found[lane / 4UZ][lane % 4UZ], WithinAbs(double{expected[lane / 4UZ][lane % 4UZ]}, 1e-5));
    });
}

TEST_CASE_METHOD(shading::Probes, "A clip at 24 shown at 60 cuts once, at the first frame of the new shot, and once more when it runs back", "[gpu][shading]") {
    constexpr auto frames = 24UZ;
    constexpr double cut = 5.0 / 24.0;
    const auto pace = GENERATE(1.0, -1.0);
    CAPTURE(pace);
    const auto moment = [&](std::size_t frame) { return pace > 0.0 ? static_cast<double>(frame) / 60.0 : 0.4 - static_cast<double>(frame) / 60.0; };
    const auto fields = std::views::indices(frames) | std::views::transform([&](std::size_t frame) {
        auto field = motion_field_displacement(-1.0F / 24.0F);
        field.moment = static_cast<float>(cut - moment(frame));
        return field;
    }) | std::ranges::to<std::vector>();
    const auto found =
        texture_probe<std::array<float, 4>>("motion_cut_probe", frames, MTLSizeMake(1, 1, 1), std::array{std::array{0.0F, 0.0F, -1.0F, 0.0F}}, fields, std::array{static_cast<float>(-pace / 60.0)});
    const auto shows_new = [&](std::size_t frame) { return moment(frame) >= cut - 1e-6; };
    CHECK(std::ranges::count_if(found, [](const auto& row) static { return row[0] != 0.0F; }) == 1);
    std::ranges::for_each(std::views::iota(1UZ, frames), [&](std::size_t frame) {
        CAPTURE(frame);
        CHECK((found[frame][0] != 0.0F) == (shows_new(frame) != shows_new(frame - 1UZ)));
    });
}

}
