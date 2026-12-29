#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <functional>
#include <limits>
#include <ranges>
#include <string_view>
#include <vector>

#include "graphics/imaging/color/grading.h"
#include "graphics/shading/color/transfers.h"
#include "metal/image.hxx"
#include "testing/tolerance.hxx"

namespace imaging {
namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr double endless = std::numeric_limits<double>::infinity();
constexpr test::Tolerance pq_tolerance{.absolute = 1e-9, .relative = 2e-4};
constexpr test::Tolerance hlg_tolerance{.absolute = 2e-6, .relative = 2e-5};

// --- [TYPES] ---------------------------------------------------------------------------

struct Published {
    std::string_view name;
    shading_transfer curve;
    double (*code)(double light);
    double least{-endless};
    double most{endless};
    test::Tolerance within{.absolute = 3e-7, .relative = 2e-5};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto uniform = [](double level) static { return packed_float3{.x = float(level), .y = float(level), .z = float(level)}; };

constexpr auto power = [](double exponent, double offset, shading_transfer_below below) static {
    return shading_transfer{.law = shading_transfer_law_power, .below = below, .exponent = uniform(exponent), .offset = uniform(offset)};
};

constexpr auto pq = [](float white) static { return shading_transfer{.law = shading_transfer_law_pq, .range = {.white = white, .peak = 10'000}}; };

constexpr auto pq_code = [](double nits) static {
    const double powered = std::pow(std::clamp(nits / 10'000, 0.0, 1.0), 2610.0 / 16384);
    return std::pow((3424 + 2413 * 32 * powered) / (4096 + 2392 * 32 * powered), 2523.0 / 32);
};

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Each curve gives light the code its standard publishes and takes it back, and an absent channel stays absent beside it", "[gpu][color]") {
    const std::array curves{
        Published{
            .name = "CIE 1976 lightness",
            .curve = power(3, 0.16, shading_transfer_below_continued),
            .code = [](double light) { return light > 216.0 / 24389 ? 1.16 * std::cbrt(light) - 0.16 : light * 24389 / 2700; }
        },
        Published{.name = "BT.1886", .curve = power(2.4, 0, shading_transfer_below_continued), .code = [](double light) { return std::pow(std::max(light, 0.0), 1 / 2.4); }, .least = 0},
        Published{.name = "BT.1886, mirrored", .curve = power(2.4, 0, shading_transfer_below_mirrored), .code = [](double light) { return std::copysign(std::pow(std::abs(light), 1 / 2.4), light); }},
        Published{.name = "BT.1886, straight below 0", .curve = power(2.4, 0, shading_transfer_below_kept), .code = [](double light) { return light < 0 ? light : std::pow(light, 1 / 2.4); }},
        Published{
            .name = "ACEScc",
            .curve = shading_transfer_acescc,
            .code = [](double light) { return (std::log2(light < 0x1p-15 ? 0x1p-16 + std::max(light, 0.0) / 2 : light) + 9.72) / 17.52; },
            .least = 0,
            .most = 65504
        },
        Published{
            .name = "ARRI LogC3",
            .curve =
                {.law = shading_transfer_law_logarithmic,
                    .logarithm =
                        {.log2_slope = uniform(0.247190 * std::log10(2)),
                            .log_side_offset = uniform(0.385537),
                            .linear_side_slope = uniform(5.555556),
                            .linear_side_offset = uniform(0.052272),
                            .has_camera = 1U,
                            .linear_side_break = uniform(0.010591),
                            .linear_slope = uniform(5.367655)}},
            .code = [](double light) { return light > 0.010591 ? 0.247190 * std::log10(5.555556 * light + 0.052272) + 0.385537 : 5.367655 * light + 0.092809; }
        },
        Published{
            .name = "Apple Log",
            .curve =
                {.law = shading_transfer_law_logarithmic,
                    .logarithm = {.log2_slope = uniform(0.08550479), .log_side_offset = uniform(0.69336945), .linear_side_slope = uniform(1), .linear_side_offset = uniform(0.00964052)},
                    .segment = shading_transfer_segment_power,
                    .joint = 0.01F,
                    .power = {.x = 47.28711236F, .y = 0.05641088F, .z = 2}},
            .code = [](double light) { return light >= 0.01 ? 0.08550479 * std::log2(light + 0.00964052) + 0.69336945 : 47.28711236 * std::pow(std::max(light + 0.05641088, 0.0), 2); },
            .least = -0.05641088
        },
        Published{.name = "ST 2084 over 100 nits", .curve = pq(100), .code = [](double light) { return pq_code(100 * light); }, .least = 0, .most = 100, .within = pq_tolerance},
        Published{.name = "ST 2084 over 203 nits", .curve = pq(203), .code = [](double light) { return pq_code(203 * light); }, .least = 0, .most = 10'000 / 203.0, .within = pq_tolerance}
    };
    constexpr std::array lights{-0.25, 0.0, 0x1p-17, 1.9 * 0x1p-16, 2.1 * 0x1p-16, 0.002, 0.0105, 0.0107, 0.18, 1.0, 4.0, 131072.0};
    constexpr float absent = std::numeric_limits<float>::quiet_NaN();
    std::ranges::for_each(curves, [&](const Published& published) {
        const auto agrees = [&](std::uint32_t inverted, auto given, auto wanted) {
            const auto input = lights | std::views::transform([&](double light) { return std::array{float(given(light)), absent, float(given(light)), 1.0F}; }) | std::ranges::to<std::vector>();
            const auto actual = transform_row("imaging_transfer", imaging_transfer{.curve = published.curve, .inverted = inverted}, input);
            std::ranges::for_each(std::views::zip(lights, actual), [&](const auto& row) {
                const auto& [light, pixel] = row;
                CAPTURE(published.name, inverted, light);
                CHECK(std::isnan(pixel[1]));
                CHECK_THAT((std::array{pixel[0], pixel[2]}), Catch::Matchers::RangeEquals(std::array{wanted(light), wanted(light)}, published.within));
            });
        };
        agrees(0U, std::identity{}, published.code);
        agrees(1U, published.code, [&](double light) { return std::clamp(light, published.least, published.most); });
    });
}

TEST_CASE("HLG follows the luminance of the scene by the gamma BT.2100 gives the display, above its black", "[gpu][color]") {
    const auto peak = GENERATE(500.0F, 1000.0F, 2000.0F);
    const auto black = GENERATE(0.0F, 0.005F);
    CAPTURE(peak, black);
    constexpr float white = 200;
    constexpr packed_float3 luma{.x = 0.2627F, .y = 0.6780F, .z = 0.0593F};
    constexpr auto signals = std::to_array<std::array<float, 4>>({{0.4999F, 0.5F, 0.5001F, 1}, {0.75F, 0.25F, 0.875F, 0.25F}, {0, 0, 0, 1}, {0.25F, 0.25F, 0.25F, 1}, {1, 1, 1, 1}});
    const double gamma = 1.2 + 0.42 * std::log10(double(peak) / 1000);
    const double lift = std::sqrt(3 * std::pow(double(black) / double(peak), 1 / gamma));
    const auto display = signals | std::views::transform([&](const std::array<float, 4>& signal) {
        const auto scene = [&](float code) {
            constexpr double gain = 0.17883277;
            const double lifted = (1 - lift) * double(code) + lift;
            return lifted <= 0.5 ? lifted * lifted / 3 : (std::exp((lifted - 0.5) / gain + std::log(4 * gain)) + 1 - 4 * gain) / 12;
        };
        const std::array light{scene(signal[0]), scene(signal[1]), scene(signal[2])};
        const double luminance = double(luma.x) * light[0] + double(luma.y) * light[1] + double(luma.z) * light[2];
        const double shown = luminance > 0 ? std::pow(luminance, gamma - 1) * double(peak) / double(white) : 0;
        return std::array{float(shown * light[0]), float(shown * light[1]), float(shown * light[2]), signal[3]};
    }) | std::ranges::to<std::vector>();
    const auto step = [&](std::uint32_t inverted) {
        return imaging_transfer{.curve = {.law = shading_transfer_law_hlg, .range = {.white = white, .peak = peak}, .black = black, .luminance = luma}, .inverted = inverted};
    };
    constexpr test::Tolerance within{2e-6, 2e-5};
    CHECK_THAT(transform_row("imaging_transfer", step(0U), display) | std::views::join, Catch::Matchers::RangeEquals(signals | std::views::join, hlg_tolerance));
    CHECK_THAT(transform_row("imaging_transfer", step(1U), signals) | std::views::join, Catch::Matchers::RangeEquals(display | std::views::join, hlg_tolerance));
}

TEST_CASE("A code past either end of a display signal shows black or the peak in its own channel alone", "[gpu][color]") {
    constexpr float beyond = std::numeric_limits<float>::infinity();
    constexpr shading_transfer hlg{.law = shading_transfer_law_hlg, .range = {.white = 200, .peak = 1000}, .luminance = {.x = 0.2627F, .y = 0.6780F, .z = 0.0593F}};
    const auto shown = [](const shading_transfer& curve, const std::array<float, 4>& code) static {
        return transform_row("imaging_transfer", imaging_transfer{.curve = curve, .inverted = 1U}, std::views::single(code)).front();
    };
    CHECK_THAT(shown(pq(200), {-0.1F, 2.5F, beyond, 1}), Catch::Matchers::RangeEquals(std::array{0.0F, 50.0F, 50.0F, 1.0F}, pq_tolerance));
    constexpr double scene = 0.5 * 0.5 / 3;
    const double level = scene * std::pow((0.6780 + 0.0593) * scene, 0.2) * 1000 / 200;
    CHECK_THAT(shown(hlg, {-0.25F, 0.5F, 0.5F, 1}), Catch::Matchers::RangeEquals(std::array{0.0, level, level, 1.0}, hlg_tolerance));
}

}
