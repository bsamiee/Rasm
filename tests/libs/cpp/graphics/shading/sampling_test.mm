#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <functional>
#include <limits>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "catch2/tolerance.hpp"
#include "dispatch.hpp"

extern "C" {
#include "graphics/shading/sampling.h"
}

namespace {

using shading::texture_probe;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr float nan = std::numeric_limits<float>::quiet_NaN();
constexpr float inf = std::numeric_limits<float>::infinity();
constexpr std::array borders{metal_wrap_mode_code_black, metal_wrap_mode_code_clamp, metal_wrap_mode_code_mirror, metal_wrap_mode_code_periodic};
constexpr std::array sample_cases{shading_sample_case_straight, shading_sample_case_associated};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto sample_at = [](std::array<float, 2> point, metal_wrap_mode_code wrap, metal_sampling_code sampling, int reach) static {
    return shading_sample_input{.point = std::bit_cast<packed_float2>(point), .sampling = sampling, .wrap = wrap, .reach = reach};
};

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
    switch (wrap) {
    case metal_wrap_mode_code_black:
        return index >= 0 && index < size ? std::optional{index} : std::nullopt;
    case metal_wrap_mode_code_clamp:
        return std::clamp(index, 0, size - 1);
    case metal_wrap_mode_code_periodic: {
        const int rem = index % size;
        return rem < 0 ? rem + size : rem;
    }
    case metal_wrap_mode_code_mirror: {
        const int period = 2 * size;
        const int rem = ((index % period) + period) % period;
        return rem < size ? rem : period - 1 - rem;
    }
    }
}

auto convolve_reference(std::span<const std::array<float, 4>> image, int width, int height, shading_sample_input item) -> std::array<double, 4> {
    const double lx = double(item.point.x) - 0.5;
    const double ly = double(item.point.y) - 0.5;
    const auto ox = int(std::floor(lx));
    const auto oy = int(std::floor(ly));
    const double fx = lx - double(ox);
    const double fy = ly - double(oy);
    const auto steps = std::views::iota(1 - item.reach, item.reach + 1);
    const auto weight = [&item](double delta) { return filter_weight(item.sampling, item.reach, delta); };
    const auto total = [&](double share) { return std::ranges::fold_left(steps | std::views::transform([&](int tap) { return weight(share - double(tap)); }), 0.0, std::plus{}); };
    const double denom = total(fx) * total(fy);
    const auto taps =
        steps
        | std::views::transform([&](int row) {
              return steps | std::views::transform([&, row](int col) {
                  const auto rx = wrap_index(item.wrap, ox + col, width);
                  const auto ry = wrap_index(item.wrap, oy + row, height);
                  return std::pair{weight(fy - double(row)) * weight(fx - double(col)), rx && ry ? image[(std::size_t(*ry) * std::size_t(width)) + std::size_t(*rx)] : std::array<float, 4>{}};
              });
          })
        | std::views::join
        | std::ranges::to<std::vector>();
    const auto channel = [&](std::size_t at) {
        return std::ranges::fold_left(taps | std::views::transform([at](const auto& tap) { return tap.first * double(tap.second[at]); }), 0.0, std::plus{}) / denom;
    };
    return {channel(0), channel(1), channel(2), channel(3)};
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Separable linear, cubic, and Lanczos filters match double-precision convolution across every border rule on an asymmetric image", "[gpu][shading][sampling]") {
    constexpr int width = 5;
    constexpr int height = 4;
    const auto image = std::views::indices(width * height) | std::views::transform([](int index) {
        const int col = index % width;
        const int row = index / width;
        return std::array<float, 4>{float((col + 1) * (row + 2)) / 30.0F, float((col * col) + row) / 25.0F, float((col == 2 && row == 1) ? 1.0 : 0.1 * double(col + row)), 0.85F};
    }) | std::ranges::to<std::vector>();
    constexpr std::array filters{
        std::pair{metal_sampling_code_linear, 1}, std::pair{metal_sampling_code_cubic, 2}, std::pair{metal_sampling_code_lanczos, 2}, std::pair{metal_sampling_code_lanczos, 3}
    };
    constexpr std::array points{std::array{2.35F, 1.7F}, std::array{-0.6F, 4.3F}, std::array{4.9F, -0.7F}, std::array{0.25F, 3.8F}, std::array{0.25F, 0.4F}};
    constexpr auto stride = borders.size() * filters.size();
    const auto inputs = std::views::indices(points.size() * stride) | std::views::transform([&](std::size_t index) {
        const auto [filter, reach] = filters[index % filters.size()];
        return sample_at(points[index / stride], borders[index / filters.size() % borders.size()], filter, reach);
    }) | std::ranges::to<std::vector>();
    const auto result = texture_probe<std::array<float, 4>, sample_cases>("sample_probe", inputs.size(), MTLSizeMake(width, height, 1), image, inputs);
    std::ranges::for_each(std::views::indices(inputs.size()), [&](std::size_t index) {
        const auto item = inputs[index];
        CAPTURE(item.point.x, item.point.y, item.wrap, item.sampling, item.reach);
        CHECK_THAT(result[2 * index], Catch::Matchers::RangeEquals(convolve_reference(image, width, height, item), test::Tolerance{2e-6}));
    });
}

TEST_CASE("Nearest sampling selects the correct texel across successive periods of each border rule", "[gpu][shading][sampling]") {
    constexpr std::array image{std::array<float, 4>{1, 0, 0, 1}, std::array<float, 4>{0, 1, 0, 1}, std::array<float, 4>{0, 0, 1, 1}};
    const auto inputs = std::views::iota(-8, 10)
                        | std::views::transform([](int x) static {
                              return borders | std::views::transform([x](metal_wrap_mode_code border) { return sample_at({float(x) + 0.5F, 0.5F}, border, metal_sampling_code_nearest, 1); });
                          })
                        | std::views::join
                        | std::ranges::to<std::vector>();
    const auto result = texture_probe<std::array<float, 4>, std::array{shading_sample_case_straight}>("sample_probe", inputs.size(), MTLSizeMake(image.size(), 1, 1), image, inputs);
    std::ranges::for_each(std::views::zip(inputs, result), [&](const auto& row) {
        const auto [input, pixel] = row;
        CAPTURE(input.point.x, input.wrap);
        const auto at = wrap_index(input.wrap, int(std::floor(input.point.x)), int(image.size()));
        CHECK(pixel == (at ? image[std::size_t(*at)] : std::array<float, 4>{}));
    });
}

TEST_CASE("Nonfinite sample positions cannot select an edge texel", "[gpu][shading][sampling]") {
    constexpr std::array<std::array<float, 4>, 1> image{{{1, 1, 1, 1}}};
    constexpr std::array invalid{std::array{nan, 0.5F}, std::array{0.5F, inf}, std::array{-inf, 0.5F}};
    const auto inputs = std::views::indices(invalid.size() * borders.size())
                        | std::views::transform([&invalid](std::size_t index) { return sample_at(invalid[index / borders.size()], borders[index % borders.size()], metal_sampling_code_nearest, 1); })
                        | std::ranges::to<std::vector>();
    const auto result = texture_probe<std::array<float, 4>, std::array{shading_sample_case_straight}>("sample_probe", inputs.size(), MTLSizeMake(1, 1, 1), image, inputs);
    CHECK_THAT(result, Catch::Matchers::RangeEquals(std::views::repeat(std::array<float, 4>{}, inputs.size())));
}

TEST_CASE("Signed-lobe reconstruction clears negative alpha and retains straight color on overshoot", "[gpu][shading][sampling]") {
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
    std::ranges::for_each(std::views::indices(inputs.size()) | std::views::stride(2), [&](std::size_t index) {
        CAPTURE(inputs[index].sampling, inputs[index].reach);
        const auto lobes = std::span{result}.subspan(2 * index, 4);
        REQUIRE(lobes[0][3] < 0);
        CHECK(lobes[1] == clear);
        REQUIRE(lobes[2][3] > 1);
        CHECK_THAT(lobes[3], Catch::Matchers::RangeEquals(opaque, test::Tolerance{1e-6}));
    });
}

}
