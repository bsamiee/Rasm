#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <magic_enum/magic_enum.hpp>
#include <simd/vector_types.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <functional>
#include <limits>
#include <mdspan>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "dispatch.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/shading/textures.h"
}

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr float nan = std::numeric_limits<float>::quiet_NaN();
constexpr float inf = std::numeric_limits<float>::infinity();
constexpr auto borders = magic_enum::enum_values<metal_wrap_mode_code>();
constexpr auto sample_cases = magic_enum::enum_values<shading_sample_case>();

// --- [OPERATIONS] ----------------------------------------------------------------------

auto filter_weight(metal_sampling_code sampling, int reach, double delta) -> double {
    const double dist = std::abs(delta);
    switch (sampling) {
    case metal_sampling_code_nearest:
        return dist < 0.5 ? 1.0 : 0.0;
    case metal_sampling_code_linear:
        return std::max(1.0 - dist, 0.0);
    case metal_sampling_code_cubic: {
        constexpr double slope = -0.75;
        return dist < 1.0   ? ((slope + 2.0) * dist * dist * dist) - ((slope + 3.0) * dist * dist) + 1.0
               : dist < 2.0 ? (slope * dist * dist * dist) - (5.0 * slope * dist * dist) + (8.0 * slope * dist) - (4.0 * slope)
                            : 0.0;
    }
    case metal_sampling_code_lanczos:
        return dist == 0.0            ? 1.0
               : dist < double(reach) ? double(reach) * std::sin(std::numbers::pi * dist) * std::sin(std::numbers::pi * dist / double(reach)) / (std::numbers::pi * std::numbers::pi * dist * dist)
                                      : 0.0;
    }
}

auto wrap_index(metal_wrap_mode_code wrap, int index, int size) -> std::optional<int> {
    const auto cycle = [index](int period) {
        const int remainder = index % period;
        return remainder < 0 ? remainder + period : remainder;
    };
    switch (wrap) {
    case metal_wrap_mode_code_black:
        return index >= 0 && index < size ? std::optional{index} : std::nullopt;
    case metal_wrap_mode_code_clamp:
        return std::clamp(index, 0, size - 1);
    case metal_wrap_mode_code_periodic:
        return cycle(size);
    case metal_wrap_mode_code_mirror: {
        const int period = 2 * size;
        const int at = cycle(period);
        return std::min(at, period - 1 - at);
    }
    }
}

auto convolve_reference(std::mdspan<const std::array<float, 4>, std::dextents<int, 2>> image, shading_sample_input item) -> std::array<double, 4> {
    const auto taps = [item](float coordinate, int size) {
        const double centered = double(coordinate) - 0.5;
        const auto origin = int(std::floor(centered));
        const double share = centered - double(origin);
        return std::views::iota(1 - item.reach, item.reach + 1) | std::views::transform([item, size, origin, share](int tap) {
            return std::pair{wrap_index(item.wrap, origin + tap, size), filter_weight(item.sampling, item.reach, share - double(tap))};
        });
    };
    const auto columns = taps(item.point.x, image.extent(1)) | std::ranges::to<std::vector>();
    const double horizontal_total = std::ranges::fold_left(columns | std::views::values, 0.0, std::plus{});
    const auto [sum, vertical_total] = std::ranges::fold_left(taps(item.point.y, image.extent(0)), std::pair{simd_double4{}, 0.0}, [&](const auto& accumulated, const auto& row_tap) {
        const auto& [row, vertical] = row_tap;
        const auto through_row = [&] {
            return std::ranges::fold_left(columns, accumulated.first, [&](simd_double4 held, const auto& column_tap) {
                const auto& [column, horizontal] = column_tap;
                const auto sample = column ? std::bit_cast<simd_float4>(image[*row, *column]) : simd_float4{};
                return held + (vertical * horizontal) * __builtin_convertvector(sample, simd_double4);
            });
        };
        return std::pair{row ? through_row() : accumulated.first, accumulated.second + vertical};
    });
    return std::bit_cast<std::array<double, 4>>(sum / (horizontal_total * vertical_total));
}

// --- [FIXTURES] ------------------------------------------------------------------------

struct Filter {
    metal_sampling_code sampling;
    int reach;
};

constexpr std::array nearest_filter{Filter{.sampling = metal_sampling_code_nearest, .reach = 1}};

constexpr auto sample_at = [](std::array<float, 2> point, metal_wrap_mode_code wrap, metal_sampling_code sampling, int reach) static {
    return shading_sample_input{.point = std::bit_cast<packed_float2>(point), .sampling = sampling, .wrap = wrap, .reach = reach};
};

auto sample_grid(std::ranges::viewable_range auto&& points, std::span<const Filter> filters) -> std::vector<shading_sample_input> {
    const auto samples = std::views::indices(borders.size() * filters.size());
    return std::forward<decltype(points)>(points)
           | std::views::transform([samples, filters](std::array<float, 2> point) {
                 return samples | std::views::transform([point, filters](std::size_t index) {
                     const auto& filter = filters[index % filters.size()];
                     return sample_at(point, borders[index / filters.size()], filter.sampling, filter.reach);
                 });
             })
           | std::views::join
           | std::ranges::to<std::vector>();
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(shading::Probes, "Separable linear, cubic, and Lanczos filters match double-precision convolution across every border rule on an asymmetric image", "[gpu][shading][sampling]") {
    constexpr int width = 5;
    constexpr int height = 4;
    const auto image = std::views::indices(width * height) | std::views::transform([](int index) {
        const int col = index % width;
        const int row = index / width;
        return std::array<float, 4>{float((col + 1) * (row + 2)) / 30.0F, float((col * col) + row) / 25.0F, float((col == 2 && row == 1) ? 1.0 : 0.1 * double(col + row)), 0.85F};
    }) | std::ranges::to<std::vector>();
    constexpr std::array filters{
        Filter{.sampling = metal_sampling_code_linear, .reach = 1},
        Filter{.sampling = metal_sampling_code_cubic, .reach = 2},
        Filter{.sampling = metal_sampling_code_lanczos, .reach = 2},
        Filter{.sampling = metal_sampling_code_lanczos, .reach = 3}
    };
    constexpr std::array points{std::array{2.35F, 1.7F}, std::array{-0.6F, 4.3F}, std::array{4.9F, -0.7F}, std::array{0.25F, 3.8F}, std::array{0.25F, 0.4F}};
    const auto inputs = sample_grid(points, filters);
    const std::mdspan pixels{image.data(), std::dextents<int, 2>{height, width}};
    const auto result = texture_probe<std::array<float, 4>, sample_cases>("sample_probe", inputs.size(), MTLSizeMake(width, height, 1), image, inputs);
    std::ranges::for_each(std::views::zip(inputs, result.values<shading_sample_case_straight>()), [&](const auto& observation) {
        const auto& [item, actual] = observation;
        CAPTURE(item.point.x, item.point.y, item.wrap, item.sampling, item.reach);
        CHECK_THAT(actual, Catch::Matchers::RangeEquals(convolve_reference(pixels, item), test::Tolerance{2e-6}));
    });
}

TEST_CASE_METHOD(shading::Probes, "Nearest sampling selects the texel of each border rule in successive periods, and none at a position that is no number", "[gpu][shading][sampling]") {
    constexpr std::array image{std::array<float, 4>{1, 0, 0, 1}, std::array<float, 4>{0, 1, 0, 1}, std::array<float, 4>{0, 0, 1, 1}};
    constexpr std::array lost{std::array{nan, 0.5F}, std::array{0.5F, inf}, std::array{-inf, 0.5F}};
    const auto points = std::views::concat(std::views::iota(-8, 10) | std::views::transform([](int x) static { return std::array{float(x) + 0.5F, 0.5F}; }), lost);
    const auto inputs = sample_grid(points, nearest_filter);
    const auto result = texture_probe<std::array<float, 4>, std::array{shading_sample_case_straight}>("sample_probe", inputs.size(), MTLSizeMake(image.size(), 1, 1), image, inputs);
    std::ranges::for_each(std::views::zip(inputs, result), [&](const auto& row) {
        const auto [input, pixel] = row;
        CAPTURE(input.point.x, input.point.y, input.wrap);
        const auto at = std::isfinite(input.point.x + input.point.y) ? wrap_index(input.wrap, int(std::floor(input.point.x)), int(image.size())) : std::nullopt;
        CHECK(pixel == (at ? image[std::size_t(*at)] : std::array<float, 4>{}));
    });
}

TEST_CASE_METHOD(shading::Probes, "Windows and box averages read the texels their offsets name and repeat the edge past it", "[gpu][shading][sampling]") {
    constexpr int width = 5;
    constexpr int height = 4;
    constexpr auto edged = [](int x, int y) static {
        const auto at = static_cast<float>((std::clamp(y, 0, height - 1) * width) + std::clamp(x, 0, width - 1));
        return std::array{at, at * at, 20 - at, 1.0F};
    };
    const auto image = shading::crossed([edged](int y, int x) { return edged(x, y); }, std::views::indices(height), std::views::indices(width));
    const auto places = shading::crossed([](int x, int y) static { return std::array{x, y}; }, std::views::iota(-3, width + 3), std::views::iota(-3, height + 3));
    const auto windows = texture_probe<std::array<float, 4>>("window_probe", places.size() * 9U, MTLSizeMake(width, height, 1), image, places);
    std::ranges::for_each(std::views::indices(windows.size()), [&](std::size_t at) {
        const auto [x, y] = places[at / 9U];
        const auto tap = static_cast<int>(at % 9U);
        CAPTURE(x, y, tap);
        CHECK(windows[at] == edged(x + (tap % 3) - 1, y + (tap / 3) - 1));
    });
    const auto boxes = shading::crossed([](float x, float y, float across, float down) static { return std::array{x, y, across, down}; },
        std::array{0.0F, 0.75F, 2.5F, 4.875F},
        std::array{0.5F, 3.625F},
        std::array{0.5F, 1.0F, 3.25F},
        std::array{1.0F, 2.75F});
    const auto averages = texture_probe<std::array<float, 4>>("area_probe", boxes.size(), MTLSizeMake(width, height, 1), image, boxes);
    std::ranges::for_each(std::views::zip(boxes, averages), [&](const auto& entry) {
        const auto& [box, average] = entry;
        CAPTURE(box);
        const auto share = [](double center, double span, int texel) static { return std::max(std::min(center + (span / 2), texel + 1.0) - std::max(center - (span / 2), double(texel)), 0.0) / span; };
        const auto reached = std::views::iota(-3, width + 3);
        const auto summed = [&](std::size_t channel) {
            return std::ranges::fold_left(
                shading::crossed([&](int x, int y) { return share(double(box[0]), double(box[2]), x) * share(double(box[1]), double(box[3]), y) * double(edged(x, y)[channel]); }, reached, reached),
                0.0,
                std::plus{});
        };
        CHECK_THAT(average, Catch::Matchers::RangeEquals(std::array{summed(0), summed(1), summed(2), 1.0}, test::Tolerance{0, 5e-6}));
    });
}

TEST_CASE_METHOD(shading::Probes, "A box past the texels one read walks still averages all it covers", "[gpu][shading][sampling]") {
    constexpr int width = 160;
    constexpr int height = 96;
    const auto image = shading::crossed(
        [](int y, int x) static {
            const double across = (x + 0.5) / width;
            const double down = (y + 0.5) / height;
            return std::array{float(across * across), float(down * down), float(across * down), 1.0F};
        },
        std::views::indices(height),
        std::views::indices(width));
    constexpr std::array boxes{std::array<float, 4>{0.5F * width, 0.5F * height, width, height}};
    const auto averages = texture_probe<std::array<float, 4>>("area_probe", boxes.size(), MTLSizeMake(width, height, 1), image, boxes);
    CHECK_THAT(averages.front(), Catch::Matchers::RangeEquals(std::array{1.0 / 3, 1.0 / 3, 0.25, 1.0}, test::Tolerance{2e-3}));
}

TEST_CASE_METHOD(shading::Probes, "Signed-lobe reconstruction clears negative alpha and retains straight color on overshoot", "[gpu][shading][sampling]") {
    constexpr std::array<float, 4> clear{};
    constexpr std::array<float, 4> opaque{0.25F, 0.5F, 0.75F, 1};
    constexpr std::array image{opaque, clear, clear, opaque, opaque, clear};
    const std::array inputs{
        sample_at({2, 0.5F}, metal_wrap_mode_code_clamp, metal_sampling_code_cubic, 2),
        sample_at({4, 0.5F}, metal_wrap_mode_code_clamp, metal_sampling_code_cubic, 2),
        sample_at({2, 0.5F}, metal_wrap_mode_code_clamp, metal_sampling_code_lanczos, 3),
        sample_at({4, 0.5F}, metal_wrap_mode_code_clamp, metal_sampling_code_lanczos, 3)
    };
    const auto result = texture_probe<std::array<float, 4>, sample_cases>("sample_probe", inputs.size(), MTLSizeMake(image.size(), 1, 1), image, inputs);
    std::ranges::for_each(result.zip(inputs) | std::views::adjacent<2> | std::views::stride(2), [&clear, &opaque](const auto& observations) {
        const auto& [negative, positive] = observations;
        const auto& [input, undershoot, cleared] = negative;
        const auto& [_, overshoot, covered] = positive;
        CAPTURE(input.sampling, input.reach);
        REQUIRE(undershoot[3] < 0);
        CHECK(cleared == clear);
        REQUIRE(overshoot[3] > 1);
        CHECK_THAT(covered, Catch::Matchers::RangeEquals(opaque, test::Tolerance{1e-6}));
    });
}

}
