#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>

#include "metal/image.hpp"

extern "C" {
#include "graphics/imaging/camera/point_spread.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Diffraction spreads white light into a star that keeps its energy and stays white as a whole", "[gpu][lens]") {
    const auto blades = GENERATE(5, 6);
    const auto obstruction = GENERATE(0.0F, 0.3F);
    CAPTURE(blades, obstruction);
    constexpr auto side = 129UZ;
    with_image(side, side, [&](const Image& image) {
        const Diffraction_spread settings{
            .block = {.width = std::int32_t{side}, .height = std::int32_t{side}, .left = 0, .top = 0},
            .iris = {.blades = blades, .rotation = 0.2F, .roundness = 1, .obstruction = obstruction, .squeeze = 1, .circumradius = 1},
            .radius = 3,
            .dispersion = 1,
            .gamut = rec709_gamut
        };
        const auto spread = image.pass("diffraction_spread", {}, {image.uniform(settings)});
        const auto total = std::ranges::fold_left(spread, std::array<double, 3>{}, [](std::array<double, 3> sum, const auto& texel) static {
            return std::array{sum[0] + double{texel[0]}, sum[1] + double{texel[1]}, sum[2] + double{texel[2]}};
        });
        CHECK_THAT(total[1], Catch::Matchers::WithinAbs(1.0, 0.03));
        CHECK_THAT(total[0] / total[1], Catch::Matchers::WithinAbs(1.0, 0.03));
        CHECK_THAT(total[2] / total[1], Catch::Matchers::WithinAbs(1.0, 0.03));
    });
}

}
