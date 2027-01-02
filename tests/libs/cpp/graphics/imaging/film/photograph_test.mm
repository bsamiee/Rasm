#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <ranges>
#include <span>
#include <vector>

#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include "graphics/imaging/film/damage.h"
#include "graphics/imaging/film/emulsions.h"
#include "graphics/imaging/film/frame.h"
#include "graphics/imaging/film/photograph.h"
#include "graphics/imaging/film/stocks.h"
#include "graphics/imaging/presets.h"
#include "graphics/shading/color/spaces.h"
#include "metal/bindings.hxx"
#include "metal/image.hxx"
#include "metal/operation.hxx"

namespace imaging {

namespace {

using test::metal::Operation_stage;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array gray_card{0.18F, 0.18F, 0.18F, 1.0F};

// --- [FIXTURES] ------------------------------------------------------------------------

auto metered(const imaging_film_gauge& gauge, const imaging_film_stock& stock = imaging_film_stock_ektachrome_100d) -> imaging_film_photograph {
    auto process = imaging_film_process_slide;
    process.camera.stock = stock;
    process.print = imaging_film_stage_metered;
    process.working = shading_color_gamut_rec709;
    return {.process = process, .gauge = gauge};
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("The camera gate masks a spectrum before it exposes the layers", "[gpu][film]") {
    constexpr auto side = 8UZ;
    test::metal::with_stage(side, side, [](const Operation_stage& stage) static {
        auto photograph = metered({.picture = {3200.0F, 3200.0F}, .pitch = 4000.0F, .rate = 24.0F});
        photograph.exposure = {.light = imaging_film_light_reflectance, .shortest = 0.55F, .interval = 0.01F};
        const imaging_film_gate gate{.opening = {0.5F, 0.5F}};
        photograph.taking.gate = &gate;
        MTLTextureDescriptor* const plate = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:side height:side mipmapped:NO];
        plate.textureType = MTLTextureType2DArray;
        plate.storageMode = MTLStorageModeShared;
        const id<MTLTexture> spectrum = [stage.device newTextureWithDescriptor:plate];
        const std::vector samples(side * side, 1.0F);
        [spectrum replaceRegion:MTLRegionMake2D(0U, 0U, side, side) mipmapLevel:0U slice:0U withBytes:samples.data() bytesPerRow:side * sizeof(float) bytesPerImage:samples.size() * sizeof(float)];
        const auto light = stage.picture(imaging_film_plan, photograph, imaging_film_role_light, {{.role = imaging_film_role_spectrum, .object = spectrum}});
        CHECK(std::ranges::max(light[(side + 1U) * (side / 2U)]) > 0.0F);
        CHECK((light.front() == std::array<float, 4>{}));
    });
}

TEST_CASE("A metered gray card on a slide lets through about a tenth of the light", "[gpu][film]") {
    const auto stock = GENERATE(std::cref(imaging_film_stock_ektachrome_100d), std::cref(imaging_film_stock_kodachrome_64));
    test::metal::with_stage(8U, 8U, [&](const Operation_stage& stage) {
        const auto light =
            stage.picture(imaging_film_plan, metered(imaging_film_gauge_still35, stock), imaging_film_role_transmitted, {{.role = imaging_film_role_scene, .object = stage.solid(gray_card)}}).front();
        CHECK(light[1] > 0.05F);
        CHECK(light[1] < 0.2F);
    });
}

TEST_CASE("Even Tri-X at a density of 1 has the rms granularity of 17 its data sheet states through 48 um, in the same clumps at two pitches", "[gpu][film]") {
    constexpr auto side = 512U;
    test::metal::with_stage(side, side, [](const Operation_stage& stage) static {
        const auto averaged = [](std::span<const std::array<float, 4>> pixels, std::size_t block) static {
            const auto across = side / block;
            return std::views::indices(across * across) | std::views::transform([=](std::size_t at) {
                const auto sum = std::ranges::fold_left(std::views::indices(block * block), 0.0, [&](double held, std::size_t tap) {
                    return held + double{pixels[(at / across * block + tap / block) * side + at % across * block + tap % block][0]};
                });
                return sum / static_cast<double>(block * block);
            }) | std::ranges::to<std::vector>();
        };
        constexpr double published = 0.017;
        constexpr double aperture = 42.5;
        constexpr float exposure = 3.31F;
        const auto light = stage.solid({exposure, exposure, exposure, 1.0F});
        const auto scanned = [&](std::uint32_t pixel) {
            auto photograph = metered(imaging_film_gauge_still35, imaging_film_stock_tri_x_400);
            photograph.whole = {.x = 36'000U / pixel, .y = 24'000U / pixel};
            photograph.camera.grain = {.x = 1.0F, .y = 1.0F, .z = 1.0F};
            return stage.picture(imaging_film_plan, photograph, imaging_film_role_negative, {{.role = imaging_film_role_light, .object = light}});
        };
        const auto coarse = scanned(8U);
        const auto fine = scanned(4U);
        const auto granularity = [&](std::span<const std::array<float, 4>> density, double pixel) {
            const auto [mean, deviation] = moments(averaged(density, static_cast<std::size_t>(std::lround(aperture / pixel))));
            CHECK_THAT(mean, Catch::Matchers::WithinAbs(1.0, 0.05));
            CHECK_THAT(deviation, Catch::Matchers::WithinRel(published, 0.2));
        };
        granularity(coarse, 8.0);
        granularity(fine, 4.0);
        const auto halved = averaged(fine, 2UZ);
        const auto same = std::views::indices(halved.size()) | std::views::transform([&](std::size_t at) { return double{coarse[at / (side / 2U) * side + at % (side / 2U)][0]}; });
        const auto [left, fine_grain] = moments(halved);
        const auto [right, coarse_grain] = moments(same);
        const auto product = [&](double one, double other) { return (one - left) * (other - right); };
        const auto covariance = std::ranges::fold_left(std::views::zip_transform(product, halved, same), 0.0, std::plus{}) / static_cast<double>(halved.size());
        CHECK(covariance / (fine_grain * coarse_grain) > 0.9);
    });
}

TEST_CASE("Grain is as strong wherever the gate holds the film, and a negative given back makes the picture it led to", "[gpu][film]") {
    test::metal::with_stage(256U, 256U, [](const Operation_stage& stage) static {
        constexpr std::uint32_t across = 1920U;
        const test::metal::Supplied scene{.role = imaging_film_role_scene, .object = stage.solid(gray_card)};
        const test::metal::Supplied negative{.role = imaging_film_role_negative, .object = stage.target()};
        auto photograph = metered(imaging_film_gauge_super16);
        photograph.whole = {.x = across, .y = 1080U};
        photograph.camera.grain = {.x = 1.0F, .y = 1.0F, .z = 1.0F};
        imaging_film_gate gate{.opening = {2.0F, 2.0F}};
        photograph.showing.gate = &gate;
        const auto projected = [&](const test::metal::Supplied& source) { return stage.picture(imaging_film_plan, photograph, imaging_film_role_projected, {source}); };
        const auto still = projected(scene);
        const auto half_pixel = 0.5F * photograph.gauge.picture.x / static_cast<float>(across);
        gate.shift = {half_pixel, half_pixel};
        const auto moved = projected(scene);
        stage.run(imaging_film_plan, photograph, negative, {scene});
        const auto held = projected(negative);
        const auto [light, grain] = moments(still | std::views::elements<1>);
        const auto [shifted_light, shifted_grain] = moments(moved | std::views::elements<1>);
        CHECK(grain / light > 0.01);
        CHECK_THAT(shifted_grain / shifted_light, Catch::Matchers::WithinRel(grain / light, 0.05));
        CHECK(std::ranges::equal(moved | std::views::elements<1>, held | std::views::elements<1>, [](float left, float right) static { return std::abs(left - right) < 2e-3F; }));
    });
}

TEST_CASE("A gate crops each axis about its own center and casts a wider shadow farther from the film", "[gpu][film]") {
    constexpr std::uint32_t side = 32U;
    test::metal::with_stage(side, side, [](const Operation_stage& stage) static {
        const auto scene = stage.solid(gray_card);
        auto photograph = metered({.picture = {3200.0F, 3200.0F}, .pitch = 4000.0F, .rate = 24.0F});
        imaging_film_gate gate{.marking = {.defocus = 0.5F}, .opening = {0.5F, 0.75F}, .center = {400.0F, 0.0F}};
        photograph.showing.gate = &gate;
        const auto shown = [&] { return stage.picture(imaging_film_plan, photograph, imaging_film_role_projected, {{.role = imaging_film_role_scene, .object = scene}}); };
        const auto sharp = shown();
        gate.clearance = 800.0F;
        const auto soft = shown();
        constexpr auto outside = side * (side / 2U) + 11U;
        CHECK(sharp[outside][1] < soft[outside][1]);
        CHECK(soft[outside + 1U][1] < sharp[outside + 1U][1]);
        CHECK(sharp[side * 5U + 16U][1] > sharp[side * 3U + 16U][1]);
    });
}

TEST_CASE("A scratch runs on over the line between two frames of a strip that slipped", "[gpu][film]") {
    constexpr std::uint32_t width = 64U;
    test::metal::with_stage(width, 48U, [](const Operation_stage& stage) static {
        constexpr std::uint32_t line = 24U * width;
        const imaging_film_marks scratch{.shape = imaging_film_mark_stroke, .span = {.first = -2, .count = 10U}, .width = 1000.0F, .depth = 1.0e+4F};
        const imaging_film_damage damage{.marking = {.amount = 1.0F}};
        const imaging_film_gate gate{.opening = {2.0F, 2.0F}, .slip = {.frame = 0, .distance = 0.5F}};
        auto photograph = metered({.picture = {6400.0F, 4800.0F}, .pitch = 6400.0F, .travel = 0.0F, .rate = 24.0F});
        photograph.camera.damage = &damage;
        photograph.camera.wear = {.marks = &scratch, .mark_count = 1U};
        photograph.showing.gate = &gate;
        const auto seen = stage.picture(imaging_film_plan, photograph, imaging_film_role_projected, {{.role = imaging_film_role_scene, .object = stage.solid(gray_card)}});
        CHECK(seen[line + 32U][1] > 0.5F);
        CHECK(seen[line + 8U][1] < 0.03F);
        CHECK(seen[8U][1] > 2.0F * seen[line + 8U][1]);
    });
}

}
