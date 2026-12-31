#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <span>
#include <vector>

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include "graphics/imaging/warping/pixel_sort.h"
#include "metal/image.hxx"

namespace imaging {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto spans(imaging_measure measure, float low, float high) -> imaging_spans {
    return {.measure = measure, .light = {.rgb = {.x = 0.25F, .y = 0.5F, .z = 0.25F}}, .low = low, .high = high, .share = 1.0F};
}

// --- [FIXTURES] ------------------------------------------------------------------------

auto line_keys(std::span<const std::array<float, 4>> line, const imaging_spans& settings) -> std::vector<std::array<float, 4>> {
    return with_image(line.size(), 1, [&](const Image& image) {
        const imaging_sort_frame frame{.width = static_cast<std::uint32_t>(line.size()), .height = 1U};
        return image.pass("imaging_sort_keys", {nil, image.plane(line, image.extent.width), nil}, {image.uniform(settings), image.uniform(frame)});
    });
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Hue intervals close at both ends and reverse their seam order when sorted backwards", "[gpu][warping]") {
    const auto descending = GENERATE(0U, 1U);
    const auto [start, finish] = GENERATE(table<int, int>({{5, 1}, {1, 3}, {2, 2}}));
    const auto alpha = GENERATE(0.25F, 1.0F);
    CAPTURE(start, finish, descending, alpha);
    const auto premultiply = [alpha](const auto& primary) { return std::array{alpha * primary[0], alpha * primary[1], alpha * primary[2], alpha}; };
    const auto line = hue_wheel | std::views::transform(premultiply) | std::ranges::to<std::vector>();
    constexpr auto sectors = std::ssize(hue_wheel);
    const auto hue = [](std::ptrdiff_t sector) static { return static_cast<float>(sector) / sectors; };
    auto settings = spans(imaging_measure_hue, hue(start), hue(finish));
    settings.descending = descending;
    std::ranges::for_each(std::views::enumerate(line_keys(line, settings)), [&](const auto& item) {
        const auto& [sector, key] = item;
        const bool included = (sector - start + sectors) % sectors <= (finish - start + sectors) % sectors;
        const bool after_seam = start > finish && (descending != 0U ? sector >= start : sector < start);
        CAPTURE(sector);
        CHECK_THAT(key[0], Catch::Matchers::WithinAbs(included ? static_cast<double>(hue(descending != 0U ? -sector : sector)) : 0.0, 1e-6));
        CHECK_THAT(key[1], Catch::Matchers::WithinAbs(included ? 1 : 0, 0));
        CHECK_THAT(key[2], Catch::Matchers::WithinAbs(included && after_seam ? 1 : 0, 0));
        CHECK_THAT(key[3], Catch::Matchers::WithinAbs(static_cast<double>(sector), 0));
    });
}

TEST_CASE("Luminance sorting recovers straight light but excludes hidden colors", "[gpu][warping]") {
    const auto alpha = GENERATE(0.0F, 0.125F, 1.0F);
    const auto scale = alpha > 0 ? alpha : 1.0F;
    CAPTURE(alpha);
    const auto actual = line_keys(std::views::single(std::array{scale, scale * 0.5F, 0.0F, alpha}), spans(imaging_measure_light, 0.5F, 0.75F));
    CHECK(actual.front() == (alpha > 0 ? std::array{0.5F, 1.0F, 0.0F, 0.0F} : std::array<float, 4>{}));
}

}
