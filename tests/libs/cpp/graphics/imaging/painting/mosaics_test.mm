#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>

#include "metal/image.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/painting/mosaics.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Cell means weight each texel by the share of the cell it covers and drop transparent texels", "[gpu][painting]") {
    with_image(2, 1, [](const Image& image) static {
        constexpr std::array<std::array<float, 4>, 5> row{{{1.0F, 0.0F, 0.0F, 1.0F}, {2.0F, 0.0F, 0.0F, 1.0F}, {4.0F, 0.0F, 0.0F, 1.0F}, {8.0F, 0.0F, 0.0F, 1.0F}, {16.0F, 0.0F, 0.0F, 0.0F}}};
        const auto actual = image.pass("cell_means", {image.plane(row, row.size())});
        const float span = static_cast<float>(row.size()) / static_cast<float>(image.extent.width);
        const std::array expected{std::array{(row[0][0] + row[1][0] + 0.5F * row[2][0]) / span, 0.0F, 0.0F, 1.0F}, std::array{(0.5F * row[2][0] + row[3][0]) / span, 0.0F, 0.0F, 1.5F / span}};
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger, const auto& texel) {
            CAPTURE(x);
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(expected[x], test::Tolerance{1e-5}));
        });
    });
}

TEST_CASE("Cell means fold a row as wide as a texture into one cell", "[gpu][painting]") {
    const auto actual = with_image(1, 1, [](const Image& image) static {
        const auto row = image.plane(Image::table_width, 1, [](NSUInteger x, NSUInteger) static { return std::array{x % 2U == 0U ? 1.0F : 0.5F, 0.25F, 0.0F, 1.0F}; });
        return image.pass("cell_means", {row});
    });
    CHECK_THAT(actual[0], Catch::Matchers::RangeEquals(std::array{(1.0F + 0.5F) / 2.0F, 0.25F, 0.0F, 1.0F}, test::Tolerance{1e-6}));
}

TEST_CASE("Site means average the fine image over each Voronoi cell and read the site itself where the cell leaves the image", "[gpu][painting]") {
    with_image(10, 10, [](const Image& image) static {
        constexpr NSUInteger reference = 64;
        constexpr NSUInteger fine = 32;
        constexpr float pitch = 8.0F;
        const auto source = image.solid({0.0F, 0.0F, 0.0F, 1.0F}, reference, reference);
        const auto ramp = image.plane(fine, fine, [](NSUInteger x, NSUInteger y) static { return std::array{static_cast<float>(x) / fine, static_cast<float>(y) / fine, 0.0F, 1.0F}; });
        Mosaic_sites settings{};
        settings.pitch = pitch;
        settings.cells.scale_x = 1.0F;
        settings.cells.scale_y = 1.0F;
        settings.cells.octaves = {.detail = 0.0F, .roughness = 0.5F, .lacunarity = 2.0F};
        settings.cells.dimensions = 2;
        settings.cells.basis = metal_noise_basis_code_voronoi;
        settings.cells.voronoi = {.feature = metal_voronoi_feature_code_f1, .exponent = 2.0F, .randomness = 0.0F, .smoothness = 0.0F};
        const auto actual = image.pass("mosaic_site_means", {source, ramp}, {image.uniform(settings)});
        const auto expected = [](NSUInteger position) static {
            constexpr int origin = -5;
            const int cell = static_cast<int>(position) + origin;
            const float uv = ((static_cast<float>(cell) + 0.5F) * pitch / reference) + 0.5F;
            return std::clamp(uv * fine - 0.5F, 0.0F, fine - 1.0F) / fine;
        };
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger y, const auto& texel) {
            CAPTURE(x, y);
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(std::array{expected(x), expected(y), 0.0F, 1.0F}, test::Tolerance{1e-5}));
        });
    });
}

}
