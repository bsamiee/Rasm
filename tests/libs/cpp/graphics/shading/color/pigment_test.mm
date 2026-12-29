#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <ranges>

#include "graphics/shading/dispatch.hxx"
#include "testing/tolerance.hxx"

namespace {

using Catch::Matchers::WithinRel;

// --- [TYPES] ---------------------------------------------------------------------------

struct Two_flux {
    double absorption;
    double scattering;
    double ground;

    auto reflected() const -> double {
        const auto turned = [this] {
            const auto extinction = 1.0 + absorption / scattering;
            const auto attenuation = std::sqrt(extinction * extinction - 1.0);
            const auto diffuse = attenuation / std::tanh(attenuation * scattering);
            return (1.0 - ground * (extinction - diffuse)) / (extinction - ground + diffuse);
        };
        const auto clear = [this] { return ground * std::exp(-2.0 * absorption); };
        const auto white = [this] { return (scattering * (1.0 - ground) + ground) / (scattering * (1.0 - ground) + 1.0); };
        return scattering == 0.0 ? clear() : absorption == 0.0 ? white() : turned();
    }

    auto passed() const -> double {
        const auto turned = [this] {
            const auto extinction = 1.0 + absorption / scattering;
            const auto attenuation = std::sqrt(extinction * extinction - 1.0);
            return attenuation / (extinction * std::sinh(attenuation * scattering) + attenuation * std::cosh(attenuation * scattering));
        };
        return scattering == 0.0 ? std::exp(-absorption) : absorption == 0.0 ? 1.0 / (1.0 + scattering) : turned();
    }
};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(graphics::shading::Probes, "A film turns back and passes the two-flux share from a clear melt to a deep white", "[gpu][shading][pigment]") {
    const auto films = graphics::shading::crossed([](float absorption, float scattering, float ground) static { return std::array{absorption, scattering, ground}; },
        std::array{0.0F, 1.0e-6F, 1.0e-3F, 0.3F, 8.0F},
        std::array{0.0F, 1.0e-6F, 1.0e-3F, 1.0F, 30.0F},
        std::array{0.0F, 0.5F, 1.0F});
    const auto result = probe<std::array<float, 2>>("two_flux_probe", films.size(), films);
    std::ranges::for_each(std::views::zip(films, result), [](const auto& entry) static {
        const auto& [film, actual] = entry;
        CAPTURE(film);
        const Two_flux want{.absorption = double{film[0]}, .scattering = double{film[1]}, .ground = double{film[2]}};
        CHECK_THAT(double(actual[0]), WithinRel(want.reflected(), 1e-4));
        CHECK_THAT(double(actual[1]), WithinRel(want.passed(), 1e-4));
    });
}

TEST_CASE_METHOD(graphics::shading::Probes, "A mix leaves from and arrives at its two colors, outside the gamut too", "[gpu][shading][pigment]") {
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

}
