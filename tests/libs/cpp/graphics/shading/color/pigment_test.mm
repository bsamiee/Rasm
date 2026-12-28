#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/shading/dispatch.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/shading/surfaces/substances.h"
}

namespace {

using Catch::Matchers::WithinRel;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array film_cases{shading_film_case_drawn, shading_film_case_opaque};
constexpr float air = 1.0F;
constexpr float linseed_oil = 1.5F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Two_flux {
    double absorption;
    double scattering;
    double ground;

    auto reflected() const -> double {
        const auto turned = [this] {
            const auto a = 1.0 + absorption / scattering;
            const auto b = std::sqrt(a * a - 1.0);
            const auto c = b / std::tanh(b * scattering);
            return (1.0 - ground * (a - c)) / (a - ground + c);
        };
        const auto clear = [this] { return ground * std::exp(-2.0 * absorption); };
        const auto white = [this] { return (scattering * (1.0 - ground) + ground) / (scattering * (1.0 - ground) + 1.0); };
        return scattering == 0.0 ? clear() : absorption == 0.0 ? white() : turned();
    }

    auto passed() const -> double {
        const auto turned = [this] {
            const auto a = 1.0 + absorption / scattering;
            const auto b = std::sqrt(a * a - 1.0);
            return b / (a * std::sinh(b * scattering) + b * std::cosh(b * scattering));
        };
        return scattering == 0.0 ? std::exp(-absorption) : absorption == 0.0 ? 1.0 / (1.0 + scattering) : turned();
    }
};

struct Drawdown {
    metal_pigment pigment;
    float share;
    float binder;
    std::array<float, 2> contrast;
};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(shading::Probes, "A film turns back and passes the two-flux share from a clear melt to a deep white", "[gpu][shading][pigment]") {
    const auto films = shading::crossed([](float absorption, float scattering, float ground) static { return std::array{absorption, scattering, ground}; },
        std::array{0.0F, 1.0e-6F, 1.0e-3F, 0.3F, 8.0F},
        std::array{0.0F, 1.0e-6F, 1.0e-3F, 1.0F, 30.0F},
        std::array{0.0F, 0.5F, 1.0F});
    const auto result = probe<std::array<float, 2>>("two_flux_probe", films.size(), films);
    std::ranges::for_each(std::views::zip(films, result), [](const auto& entry) static {
        const auto& [film, actual] = entry;
        CAPTURE(film);
        const Two_flux want{.absorption = film[0], .scattering = film[1], .ground = film[2]};
        CHECK_THAT(double(actual[0]), WithinRel(want.reflected(), 1e-4));
        CHECK_THAT(double(actual[1]), WithinRel(want.passed(), 1e-4));
    });
}

TEST_CASE_METHOD(shading::Probes, "Whiting covers as distemper and clears in oil, where titanium white covers in both", "[gpu][shading][pigment]") {
    const std::array drawdowns{
        Drawdown{.pigment = pigment_chalk, .share = 0.47F, .binder = air, .contrast = {0.35F, 0.6F}},
        Drawdown{.pigment = pigment_chalk, .share = 0.47F, .binder = linseed_oil, .contrast = {0.0F, 0.1F}},
        Drawdown{.pigment = pigment_titanium_white, .share = 0.2F, .binder = air, .contrast = {0.95F, 1.0F}},
        Drawdown{.pigment = pigment_titanium_white, .share = 0.2F, .binder = linseed_oil, .contrast = {0.95F, 1.0F}}
    };
    const auto films = drawdowns | std::views::transform([](const Drawdown& drawn) static {
        return shading_film_input{.colorants = {{.pigment = drawn.pigment, .share = drawn.share, .grind = 0.0F}, {}}, .binder = drawn.binder, .thickness = 1.0e-4F};
    }) | std::ranges::to<std::vector>();
    const auto result = probe<std::array<float, 4>, film_cases>("film_probe", films.size(), films);
    std::ranges::for_each(std::views::zip(drawdowns, result.values<shading_film_case_drawn>()), [](const auto& entry) static {
        const auto& [drawn, actual] = entry;
        CAPTURE(drawn.pigment.index, drawn.binder);
        CHECK(actual[3] >= drawn.contrast[0]);
        CHECK(actual[3] <= drawn.contrast[1]);
    });
}

TEST_CASE_METHOD(shading::Probes, "Standing water covers a bare body clear and leaves a lacquer its color", "[gpu][shading][pigment]") {
    const std::array coats{std::array{0.6F, 0.02F, 0.01F, 1.0F}, std::array{0.6F, 0.02F, 0.01F, 0.5F}, std::array{0.6F, 0.02F, 0.01F, 0.0F}};
    const std::array soaked{std::array{0.6F, 0.02F, 0.01F, 1.0F}, std::array{0.8F, 0.51F, 0.505F, 1.0F}, std::array{1.0F, 1.0F, 1.0F, 1.0F}};
    const auto result = probe<std::array<float, 4>>("rain_probe", coats.size(), coats);
    std::ranges::for_each(std::views::zip(soaked, result), [](const auto& entry) static {
        const auto& [want, actual] = entry;
        CHECK_THAT(actual, Catch::Matchers::RangeEquals(want, test::Tolerance{1e-5}));
    });
}

TEST_CASE_METHOD(shading::Probes, "A mix leaves from and arrives at its two colors, outside the gamut too", "[gpu][shading][pigment]") {
    constexpr packed_float4 gold{1.02F, 0.7F, 0.3F, 1.0F};
    constexpr packed_float4 chrome{0.7F, 0.21F, -0.03F, 1.0F};
    constexpr float trace = 1.0e-6F;
    const std::array mixes{
        shading_mix_input{.from = gold, .to = chrome, .amount = 0.0F},
        shading_mix_input{.from = gold, .to = chrome, .amount = trace},
        shading_mix_input{.from = chrome, .to = gold, .amount = trace},
        shading_mix_input{.from = chrome, .to = gold, .amount = 1.0F}
    };
    const std::array ends{gold, gold, chrome, gold};
    const auto result = probe<std::array<float, 4>>("pigment_mix_probe", mixes.size(), mixes);
    std::ranges::for_each(std::views::zip(ends, result), [](const auto& entry) static {
        const auto& [end, actual] = entry;
        CHECK_THAT(actual, Catch::Matchers::RangeEquals(std::bit_cast<std::array<float, 4>>(end), test::Tolerance{3e-3}));
    });
}

TEST_CASE_METHOD(shading::Probes, "A deep film of one pigment in oil shows the color published for it", "[gpu][shading][pigment]") {
    const std::array pigments{pigment_lead_white, pigment_vermilion, pigment_burnt_umber, pigment_chrome_oxide_green, pigment_phthalo_blue};
    const auto films = pigments | std::views::transform([](const metal_pigment& pigment) static {
        return shading_film_input{.colorants = {{.pigment = pigment, .share = 0.2F, .grind = 0.0F}, {}}, .binder = linseed_oil, .thickness = 1.0F};
    }) | std::ranges::to<std::vector>();
    const auto result = probe<std::array<float, 4>, film_cases>("film_probe", films.size(), films);
    std::ranges::for_each(std::views::zip(pigments, result.values<shading_film_case_opaque>()), [](const auto& entry) static {
        const auto& [pigment, actual] = entry;
        const auto published = std::bit_cast<std::array<float, 3>>(pigment.color);
        CHECK_THAT(std::span{actual}.first(published.size()), Catch::Matchers::RangeEquals(published, test::Tolerance{2e-3}));
    });
}

TEST_CASE_METHOD(shading::Probes, "Chrome yellow and cobalt blue mix to a green, and a coarser ultramarine tints white less", "[gpu][shading][pigment]") {
    const auto mixed = [](const metal_colorant& first, const metal_colorant& second) static { return shading_film_input{.colorants = {first, second}, .binder = linseed_oil, .thickness = 1.0e-3F}; };
    const auto tinted = [&mixed](float grind) { return mixed({.pigment = pigment_zinc_white, .share = 0.18F, .grind = 0.0F}, {.pigment = pigment_ultramarine, .share = 0.06F, .grind = grind}); };
    const std::array films{
        mixed({.pigment = pigment_chrome_yellow, .share = 0.1F, .grind = 0.0F}, {.pigment = pigment_cobalt_blue, .share = 0.1F, .grind = 0.0F}), tinted(0.0F), tinted(2.0F), tinted(4.0F)
    };
    const auto result = probe<std::array<float, 4>, film_cases>("film_probe", films.size(), films);
    const auto drawn = result.values<shading_film_case_drawn>();
    const auto& green = drawn.front();
    CAPTURE(green);
    CHECK(green[1] > green[0]);
    CHECK(green[1] > green[2]);
    const auto reds = drawn.subspan(1) | std::views::transform([](const auto& color) static { return color[0]; }) | std::ranges::to<std::vector>();
    CAPTURE(reds);
    CHECK(std::ranges::adjacent_find(reds, [](float finer, float coarser) static { return coarser < 1.3F * finer; }) == reds.end());
}

}
