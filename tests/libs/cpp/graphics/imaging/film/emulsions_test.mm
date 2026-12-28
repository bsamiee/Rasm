#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <functional>
#include <numeric>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "metal/image.hpp"
#include "relief/passes.hpp"

extern "C" {
#include "graphics/imaging/film/emulsions.h"
#include "graphics/imaging/film/frame.h"
#include "graphics/imaging/film/grain.h"
#include "graphics/imaging/film/presets.h"
#include "graphics/imaging/film/stocks.h"
}

namespace imaging {

namespace {

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr float gray_card = 0.18F;
constexpr float first_band = 0.4F;
constexpr float band_step = 0.01F;
constexpr std::size_t bands = 31U;

auto process_of(const Film_stock& stock) -> Film_process {
    Film_stage camera = film_stage_metered;
    camera.stock = stock;
    return {.camera = camera, .print = film_stage_metered, .printing = film_printing_timed, .projection = film_projection_xenon, .working = rec709_gamut};
}

struct Darkroom {
    const Image& image;
    Relief_passes passes{image};
    std::vector<Step> steps{};

    auto then(std::string entry, MTLSize grid, std::vector<id<MTLTexture>> outputs, std::vector<id<MTLTexture>> reads, const auto& record) -> void {
        const auto bind = [](NSUInteger index, id<MTLTexture> texture) static { return test::metal::Texture_binding{.index = index, .texture = texture}; };
        outputs.append_range(reads);
        steps.push_back(
            step(std::move(entry), grid, std::views::zip_transform(bind, std::views::indices(outputs.size()), outputs) | std::ranges::to<std::vector>(), {{.buffer = image.uniform(record)}}));
    }

    auto table(const Film_process& process) -> id<MTLTexture> {
        const auto extent = MTLSizeMake(film_table_width, film_table_height, 1U);
        const auto output = passes.target(extent);
        then("imaging_film_table", extent, {output}, {}, process);
        return output;
    }

    auto exposed(id<MTLTexture> table, const Film_exposure& exposure, id<MTLTexture> _Nullable color, id<MTLTexture> _Nullable slices) -> std::array<float, 4> {
        const auto output = passes.target();
        then("imaging_film_exposure", image.extent, {output}, {color, slices, nil, table}, exposure);
        return image.read(output, steps).front();
    }

    auto grained(const Film_stock& stock, id<MTLTexture> formed, float pixel) -> std::vector<float> {
        const auto process = process_of(stock);
        const Film_grain grain{
            .frame = {.gauge = film_gauge_still35, .stage = film_stage_code_camera, .index = 0, .reel = 1U, .pixel = pixel, .origin = {}},
            .amount = {.x = 1.0F, .y = 1.0F, .z = 1.0F},
            .crystals = film_crystals(process.camera)
        };
        const std::vector crystals{passes.target(), passes.target(), passes.target()};
        const std::vector clouds{passes.target(), passes.target(), passes.target()};
        const auto dyes = passes.target();
        then("imaging_film_grain", image.extent, crystals, {formed}, grain);
        then("imaging_film_clouds", image.extent, clouds, {crystals[0], crystals[1], crystals[2]}, grain);
        then("imaging_film_dyes", image.extent, {dyes}, {formed, clouds[0], clouds[1], clouds[2], table(process)}, grain);
        return image.read(dyes, steps) | std::views::transform([](const std::array<float, 4>& dye) static { return dye[0]; }) | std::ranges::to<std::vector>();
    }
};

auto slices_of(const Image& image, std::invocable<float> auto value) -> id<MTLTexture> {
    const auto texels = std::views::indices(bands) | std::views::transform([&](std::size_t band) { return value(first_band + band_step * static_cast<float>(band)); }) | std::ranges::to<std::vector>();
    return checked(image.gpu.texture(MTLSizeMake(1U, 1U, 1U), MTLPixelFormatR32Float, MTLTextureUsageShaderRead, std::as_bytes(std::span{texels}), {.slices = bands}));
}

auto averaged(std::span<const float> pixels, std::size_t width, std::size_t block) -> std::vector<double> {
    const auto across = width / block;
    return std::views::indices(across * (pixels.size() / width / block)) | std::views::transform([=](std::size_t at) {
        const auto sum = std::ranges::fold_left(std::views::indices(block * block), 0.0, [&](double held, std::size_t tap) {
            return held + static_cast<double>(pixels[(at / across * block + tap / block) * width + at % across * block + tap % block]);
        });
        return sum / static_cast<double>(block * block);
    }) | std::ranges::to<std::vector>();
}

auto moments(std::span<const double> first, std::span<const double> second) -> double {
    const auto count = static_cast<double>(first.size());
    const auto mean = [count](std::span<const double> values) { return std::ranges::fold_left(values, 0.0, std::plus{}) / count; };
    const auto [left, right] = std::pair{mean(first), mean(second)};
    return std::transform_reduce(first.begin(), first.end(), second.begin(), 0.0, std::plus{}, [=](double one, double other) { return (one - left) * (other - right); }) / count;
}

constexpr Film_exposure in_color{.light = film_light_code_color};
constexpr Film_exposure in_reflectance{.light = film_light_code_reflectance, .shortest = first_band, .interval = band_step};

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A gray card gives every layer the metered exposure under the light its stock is balanced for", "[gpu][film]") {
    const auto stock = GENERATE(std::cref(film_stock_vision3_500t), std::cref(film_stock_portra_400), std::cref(film_stock_ektachrome_100d), std::cref(film_stock_kodachrome_64));
    with_image(1U, 1U, [stock](const Image& image) {
        Darkroom darkroom{.image = image};
        const auto table = darkroom.table(process_of(stock));
        const auto layers = darkroom.exposed(table, in_color, image.solid({gray_card, gray_card, gray_card, 1.0F}), nil);
        std::ranges::for_each(std::views::indices(3U), [&](std::size_t layer) {
            CAPTURE(layer);
            CHECK_THAT(layers[layer], Catch::Matchers::WithinRel(1.0F, 0.02F));
        });
    });
}

TEST_CASE("A metered gray card on a slide lets through about a tenth of the light", "[gpu][film]") {
    const auto stock = GENERATE(std::cref(film_stock_ektachrome_100d), std::cref(film_stock_kodachrome_64));
    with_image(1U, 1U, [stock](const Image& image) {
        Darkroom darkroom{.image = image};
        const auto process = process_of(stock);
        const auto table = darkroom.table(process);
        const auto metered = darkroom.exposed(table, in_color, image.solid({gray_card, gray_card, gray_card, 1.0F}), nil);
        const Film_frame frame{.gauge = film_gauge_still35, .stage = film_stage_code_camera, .index = 0, .reel = 1U, .pixel = 6.0F, .origin = {}};
        const auto black = image.solid({});
        const std::array pictures{darkroom.passes.target(), darkroom.passes.target(), darkroom.passes.target()};
        darkroom.then("imaging_film_development", image.extent, {pictures[0]}, {image.solid(metered), black, black, table}, frame);
        darkroom.then("imaging_film_dyes", image.extent, {pictures[1]}, {pictures[0], nil, nil, nil, table}, Film_grain{.frame = frame, .amount = {}, .crystals = film_crystals(process.camera)});
        darkroom.then("imaging_film_transmission", image.extent, {pictures[2]}, {pictures[1], table}, frame);
        const auto light = image.read(pictures[2], darkroom.steps).front();
        CHECK(light[1] > 0.05F);
        CHECK(light[1] < 0.2F);
    });
}

TEST_CASE("Two paints that part in daylight match under a lamp with no light where they differ", "[gpu][film]") {
    with_image(1U, 1U, [](const Image& image) static {
        const auto plain = [](float) static { return 0.5F; };
        const auto notched = [](float wavelength) static { return std::abs(wavelength - 0.55F) < 0.025F ? 0.1F : 0.5F; };
        const auto green = [&](const Film_process& process, auto paint) {
            Darkroom darkroom{.image = image};
            return darkroom.exposed(darkroom.table(process), in_reflectance, nil, slices_of(image, paint))[1];
        };
        const auto daylight = process_of(film_stock_portra_400);
        auto diodes = daylight;
        diodes.camera.lamp.spectrum = {.shortest = 0.38F, .interval = 0.005F, .count = film_spectrum_limit, .values = {}};
        std::ranges::for_each(std::views::indices(std::size_t{film_spectrum_limit}), [&](std::size_t at) {
            const float wavelength = 0.38F + 0.005F * static_cast<float>(at);
            diodes.camera.lamp.spectrum.values[at] = std::abs(wavelength - 0.55F) < 0.04F ? 0.0F : 1.0F;
        });
        CHECK(green(daylight, notched) < 0.8F * green(daylight, plain));
        CHECK_THAT(green(diodes, notched), Catch::Matchers::WithinRel(green(diodes, plain), 1e-4F));
    });
}

TEST_CASE("Even Tri-X at a density of 1 has the rms granularity of 17 its data sheet states through 48 um", "[gpu][film]") {
    constexpr float published = 0.017F;
    constexpr double aperture = 42.5;
    const auto pixel = GENERATE(6.0F, 3.0F);
    CAPTURE(pixel);
    constexpr NSUInteger side = 512U;
    with_image(side, side, [=](const Image& image) {
        Darkroom darkroom{.image = image};
        const auto density = darkroom.grained(film_stock_tri_x_400, image.solid({1.0F, 0.0F, 0.0F, 0.0F}, side, side), pixel);
        const auto readings = averaged(density, side, static_cast<std::size_t>(std::lround(aperture / static_cast<double>(pixel))));
        CHECK_THAT(std::sqrt(moments(readings, readings)), Catch::Matchers::WithinRel(static_cast<double>(published), 0.2));
    });
}

TEST_CASE("A scan at twice the pitch shows the clumps of the finer one", "[gpu][film]") {
    constexpr NSUInteger side = 256U;
    with_image(side, side, [](const Image& image) static {
        const auto scanned = [&](float pixel) {
            Darkroom darkroom{.image = image};
            return darkroom.grained(film_stock_tri_x_400, image.solid({1.0F, 0.0F, 0.0F, 0.0F}, side, side), pixel);
        };
        const auto fine = averaged(scanned(4.0F), side, 2U);
        const auto whole = scanned(8.0F);
        const auto coarse = std::views::indices(fine.size())
                            | std::views::transform([&](std::size_t at) { return static_cast<double>(whole[at / (side / 2U) * side + at % (side / 2U)]); })
                            | std::ranges::to<std::vector>();
        CHECK(moments(fine, coarse) / std::sqrt(moments(fine, fine) * moments(coarse, coarse)) > 0.9);
    });
}

}
