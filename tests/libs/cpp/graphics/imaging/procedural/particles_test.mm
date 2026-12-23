#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cstdint>

#include "metal/image.hpp"

extern "C" {
#include "graphics/imaging/procedural/particles.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Particle layers walk a sorted mote row as wide as a texture to its last mote in either sweep", "[gpu][procedural]") {
    constexpr std::uint32_t side = 8U;
    const auto band = GENERATE_COPY(side, 1U);
    CAPTURE(band);
    with_image(side, side, [band](const Image& image) {
        Particle_layer layer{};
        layer.disc = {.blades = 6, .rotation = 0.0F, .roundness = 1.0F, .obstruction = 0.0F, .squeeze = 1.0F, .circumradius = 1.0F};
        layer.softness = 0.3F;
        layer.depth = 1.0F;
        layer.focal = 1.0F;
        layer.radiance = 1.0F;
        layer.band = band;
        layer.colors_count = 1U;
        const auto colors = image.solid({1.0F, 0.75F, 0.5F, 1.0F});
        const auto rule = image.solid({0.5F, 1.0F, 0.0F, 0.0F});
        const auto quadrature = image.solid({0.0F, 2.0F, 0.0F, 0.0F});
        const auto settings = image.uniform(layer);
        const auto origin = image.uniform(metal_grid_origin{});
        const NSUInteger bands = 1U + ((image.extent.height - 1U) / layer.band);
        constexpr std::array<std::array<float, 4>, 5> lit{{{}, {0.5F, 0.5F, 0.5F, 0.5F}, {0.0F, 0.0F, 1.0F, 0.0F}, {0.0F, 0.0F, 3.0F, 1.0F}, {-1.0F, 9.0F, 1.0F, 3.0F}}};
        const auto drawn = [&](NSUInteger count) {
            const auto motes = image.plane(count, bands, [count](NSUInteger x, NSUInteger) {
                return x + 1U == count ? std::array{1.0F, -1.0F, 9.0F, static_cast<float>(x)} : std::array{1.0F, -100.0F, -90.0F, static_cast<float>(x)};
            });
            const auto field = image.plane(count, bands * lit.size(), [&](NSUInteger x, NSUInteger y) { return x + 1U == count ? lit[y / bands] : std::array<float, 4>{}; });
            return image.pass("particle_layer", {motes, colors, field, rule, quadrature}, {settings, origin}, {}, image.extent);
        };
        const auto alone = drawn(1U);
        REQUIRE(std::ranges::any_of(alone, [](const auto& texel) static { return texel[0] > 0.0F; }));
        CHECK_THAT(drawn(Image::table_width), Catch::Matchers::RangeEquals(alone));
    });
}

}
