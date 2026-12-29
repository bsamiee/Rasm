#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <functional>
#include <limits>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "dispatch.hxx"
#include "graphics/shading/textures.h"
#include "testing/tolerance.hxx"

namespace {

using Catch::Matchers::RangeEquals;
using test::Tolerance;

// --- [VALUES] --------------------------------------------------------------------------

constexpr float nan = std::numeric_limits<float>::quiet_NaN();
constexpr float inf = std::numeric_limits<float>::infinity();
constexpr auto borders = magic_enum::enum_values<shading_texture_wrap>();

// --- [TYPES] ---------------------------------------------------------------------------

struct Filter {
    shading_texture_filter sampling;
    int reach;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto weight(const Filter& filter, double apart) -> double {
    const double far = std::abs(apart);
    const double turn = std::numbers::pi * far;
    switch (filter.sampling) {
    case shading_texture_filter_nearest:
        return far < 0.5 ? 1 : 0;
    case shading_texture_filter_linear:
        return std::max(1 - far, 0.0);
    case shading_texture_filter_cubic:
        return far < 1 ? (1.25 * far - 2.25) * far * far + 1 : far < 2 ? -0.75 * (((far - 5) * far + 8) * far - 4) : 0;
    case shading_texture_filter_lanczos:
        return far <= 0 ? 1 : far < filter.reach ? filter.reach * std::sin(turn) * std::sin(turn / filter.reach) / (turn * turn) : 0;
    }
}

auto wrapped(shading_texture_wrap wrap, int index, int size) -> std::optional<int> {
    const auto cycle = [index](int period) { return ((index % period) + period) % period; };
    switch (wrap) {
    case shading_texture_wrap_transparent_black:
        return index >= 0 && index < size ? std::optional{index} : std::nullopt;
    case shading_texture_wrap_clamp:
        return std::clamp(index, 0, size - 1);
    case shading_texture_wrap_periodic:
        return cycle(size);
    case shading_texture_wrap_mirror:
        return std::min(cycle(2 * size), 2 * size - 1 - cycle(2 * size));
    }
}

auto filtered(std::span<const float> row, float place, const shading_sample_input& item) -> double {
    const double middle = double(place) - 0.5;
    const auto nearest = static_cast<int>(std::floor(middle));
    const auto summed = [&](auto value) {
        const auto tapped = [&](int tap) { return weight({.sampling = item.sampling, .reach = item.reach}, middle - tap) * value(tap); };
        return std::ranges::fold_left(std::views::iota(nearest + 1 - item.reach, nearest + 1 + item.reach) | std::views::transform(tapped), 0.0, std::plus{});
    };
    const auto held = [&](int tap) {
        const auto at = wrapped(item.wrap, tap, static_cast<int>(row.size()));
        return at ? double(row[static_cast<std::size_t>(*at)]) : 0.0;
    };
    return summed(held) / summed([](int) static { return 1.0; });
}

auto sampled_at(std::array<float, 2> point, shading_texture_wrap wrap, Filter filter) -> shading_sample_input {
    return {.point = {point[0], point[1]}, .sampling = filter.sampling, .wrap = wrap, .reach = filter.reach};
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(graphics::shading::Probes, "Linear, cubic and Lanczos reads weigh the texels of both axes as their kernels state, past every border", "[gpu][shading][sampling]") {
    constexpr std::array across{0.2F, 0.9F, 0.1F, 0.6F, 1.0F};
    constexpr std::array down{1.0F, 0.3F, 0.7F, 0.2F};
    constexpr std::array ones{1.0F, 1.0F, 1.0F, 1.0F, 1.0F};
    const auto image = graphics::shading::crossed([](float up, float along) static { return std::array{along * up, along, up, 1.0F}; }, down, across);
    const auto inputs = graphics::shading::crossed(sampled_at,
        std::array{std::array{2.35F, 1.7F}, std::array{-0.6F, 4.3F}, std::array{4.9F, -0.7F}, std::array{0.25F, 0.4F}},
        borders,
        std::array{
            Filter{.sampling = shading_texture_filter_linear, .reach = 1},
            Filter{.sampling = shading_texture_filter_cubic, .reach = 2},
            Filter{.sampling = shading_texture_filter_lanczos, .reach = 2},
            Filter{.sampling = shading_texture_filter_lanczos, .reach = 3}
        });
    const auto result = texture_probe<std::array<float, 4>, std::array{shading_sample_case_straight}>("sample_probe", inputs.size(), MTLSizeMake(across.size(), down.size(), 1), image, inputs);
    std::ranges::for_each(std::views::zip(inputs, result), [&](const auto& row) {
        const auto& [item, actual] = row;
        CAPTURE(item.point.x, item.point.y, item.wrap, item.sampling, item.reach);
        const double along = filtered(across, item.point.x, item);
        const double up = filtered(down, item.point.y, item);
        const double wide = filtered(ones, item.point.x, item);
        const double high = filtered(std::span{ones}.first(down.size()), item.point.y, item);
        CHECK_THAT(actual, RangeEquals(std::array{along * up, along * high, wide * up, wide * high}, Tolerance{2e-6}));
    });
}

TEST_CASE_METHOD(graphics::shading::Probes, "Nearest sampling selects the texel of each border rule in successive periods, and none at a position that is no number", "[gpu][shading][sampling]") {
    constexpr std::array image{std::array<float, 4>{1, 0, 0, 1}, std::array<float, 4>{0, 1, 0, 1}, std::array<float, 4>{0, 0, 1, 1}};
    constexpr std::array lost{std::array{nan, 0.5F}, std::array{0.5F, inf}, std::array{-inf, 0.5F}};
    const auto places = std::views::iota(-8, 10) | std::views::transform([](int x) static { return std::array{float(x) + 0.5F, 0.5F}; });
    const auto inputs =
        graphics::shading::crossed(sampled_at, std::views::concat(places, lost) | std::ranges::to<std::vector>(), borders, std::array{Filter{.sampling = shading_texture_filter_nearest, .reach = 1}});
    const auto result = texture_probe<std::array<float, 4>, std::array{shading_sample_case_straight}>("sample_probe", inputs.size(), MTLSizeMake(image.size(), 1, 1), image, inputs);
    std::ranges::for_each(std::views::zip(inputs, result), [&](const auto& row) {
        const auto [input, pixel] = row;
        CAPTURE(input.point.x, input.point.y, input.wrap);
        const auto at = std::isfinite(input.point.x + input.point.y) ? wrapped(input.wrap, int(std::floor(input.point.x)), int(image.size())) : std::nullopt;
        CHECK(pixel == (at ? image[std::size_t(*at)] : std::array<float, 4>{}));
    });
}

TEST_CASE_METHOD(graphics::shading::Probes, "Windows and box averages read the texels their offsets name and repeat the edge past it", "[gpu][shading][sampling]") {
    constexpr int width = 5;
    constexpr int height = 4;
    constexpr auto edged = [](int x, int y) static {
        const auto at = static_cast<float>((std::clamp(y, 0, height - 1) * width) + std::clamp(x, 0, width - 1));
        return std::array{at, at * at, 20 - at, 1.0F};
    };
    const auto image = graphics::shading::crossed([edged](int y, int x) { return edged(x, y); }, std::views::indices(height), std::views::indices(width));
    const auto places = graphics::shading::crossed([](int x, int y) static { return std::array{x, y}; }, std::views::iota(-3, width + 3), std::views::iota(-3, height + 3));
    const auto windows = texture_probe<std::array<float, 4>>("neighbor_probe", places.size() * 9U, MTLSizeMake(width, height, 1), image, places);
    std::ranges::for_each(std::views::indices(windows.size()), [&](std::size_t at) {
        const auto [x, y] = places[at / 9U];
        const auto tap = static_cast<int>(at % 9U);
        CAPTURE(x, y, tap);
        CHECK(windows[at] == edged(x + (tap % 3) - 1, y + (tap / 3) - 1));
    });
    const auto boxes = graphics::shading::crossed([](float x, float y, float across, float down) static { return std::array{x, y, across, down}; },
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
                graphics::shading::crossed(
                    [&](int x, int y) { return share(double(box[0]), double(box[2]), x) * share(double(box[1]), double(box[3]), y) * double(edged(x, y)[channel]); }, reached, reached),
                0.0,
                std::plus{});
        };
        CHECK_THAT(average, RangeEquals(std::array{summed(0), summed(1), summed(2), 1.0}, Tolerance{0, 5e-6}));
    });
}

TEST_CASE_METHOD(graphics::shading::Probes, "A box past the texels one read walks still averages all it covers", "[gpu][shading][sampling]") {
    constexpr int width = 160;
    constexpr int height = 96;
    const auto image = graphics::shading::crossed(
        [](int y, int x) static {
            const double across = (x + 0.5) / width;
            const double down = (y + 0.5) / height;
            return std::array{float(across * across), float(down * down), float(across * down), 1.0F};
        },
        std::views::indices(height),
        std::views::indices(width));
    const auto averages = texture_probe<std::array<float, 4>>("area_probe", 1, MTLSizeMake(width, height, 1), image, std::array{std::array<float, 4>{0.5F * width, 0.5F * height, width, height}});
    CHECK_THAT(averages.front(), RangeEquals(std::array{1.0 / 3, 1.0 / 3, 0.25, 1.0}, Tolerance{2e-3}));
}

TEST_CASE_METHOD(graphics::shading::Probes, "Signed-lobe reconstruction clears negative alpha and retains straight color on overshoot", "[gpu][shading][sampling]") {
    constexpr std::array<float, 4> clear{};
    constexpr std::array<float, 4> opaque{0.25F, 0.5F, 0.75F, 1};
    constexpr std::array image{opaque, clear, clear, opaque, opaque, clear};
    const auto inputs = graphics::shading::crossed([](Filter filter, float x) static { return sampled_at({x, 0.5F}, shading_texture_wrap_clamp, filter); },
        std::array{Filter{.sampling = shading_texture_filter_cubic, .reach = 2}, Filter{.sampling = shading_texture_filter_lanczos, .reach = 3}},
        std::array{2.0F, 4.0F});
    const auto result = texture_probe<std::array<float, 4>, magic_enum::enum_values<shading_sample_case>()>("sample_probe", inputs.size(), MTLSizeMake(image.size(), 1, 1), image, inputs);
    std::ranges::for_each(result.zip(inputs), [&](const auto& row) {
        const auto& [input, straight, associated] = row;
        CAPTURE(input.sampling, input.point.x);
        const bool under = input.point.x < 3;
        CHECK((under ? straight[3] < 0 : straight[3] > 1));
        CHECK_THAT(associated, RangeEquals(under ? clear : opaque, Tolerance{1e-6}));
    });
}

}
