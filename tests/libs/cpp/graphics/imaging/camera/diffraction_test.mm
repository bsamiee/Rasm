#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cstdint>
#include <ranges>

#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/camera/diffraction.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("White light keeps its whole energy and stays white in the star of any opening, which a clear picture hung there leaves as it is", "[gpu][lens]") {
    const auto iris = GENERATE(metal_iris_parameters{.blades = 5, .rotation = 0.2F, .obstruction = 0.3F, .squeeze = 1.33F},
        metal_iris_parameters{.blades = 6, .rotation = 0.2F, .roundness = 1.0F, .obstruction = 0.3F, .squeeze = 1.33F},
        metal_iris_parameters{.blades = 11, .rotation = 0.2F, .roundness = -0.5F, .squeeze = 1.0F},
        metal_iris_parameters{.blades = 10, .rotation = 0.9F, .squeeze = 1.0F, .skew = 0.03F, .play = 0.08F, .seed = 3U},
        metal_iris_parameters{.blades = 9, .rotation = -0.4F, .roundness = 0.7F, .squeeze = 1.33F, .skew = 0.03F, .play = 0.08F, .seed = 7U});
    const auto dispersion = GENERATE(0.0F, 1.0F);
    CAPTURE(iris.blades, iris.roundness, iris.seed, dispersion);
    @autoreleasepool {
        const test::metal::Operation_stage stage{129U, 97U};
        const imaging_diffraction diffraction{.iris = iris, .radius = 0.003F, .scale = 1000.0F, .dispersion = dispersion, .gamut = rec709_gamut};
        const auto clear = stage.plane([](std::uint32_t, std::uint32_t) static { return std::array{1.0F, 1.0F, 1.0F, 1.0F}; });
        const auto alone = stage.picture(imaging_diffraction_plan, diffraction, imaging_diffraction_role_picture);
        const auto hung = stage.picture(imaging_diffraction_plan, diffraction, imaging_diffraction_role_picture, {{.role = imaging_diffraction_role_aperture, .object = clear}});
        const auto total = std::ranges::fold_left(alone, std::array<double, 3>{}, [](std::array<double, 3> sum, const std::array<float, 4>& texel) static {
            return std::array{sum[0] + double{texel[0]}, sum[1] + double{texel[1]}, sum[2] + double{texel[2]}};
        });
        CHECK_THAT(total, Catch::Matchers::RangeEquals(std::array{1.0, 1.0, 1.0}, test::Tolerance{.absolute = 0.04}));
        const auto green = std::views::transform([](const std::array<float, 4>& texel) static { return texel[1]; });
        CHECK_THAT(hung | green, Catch::Matchers::RangeEquals(alone | green, test::Tolerance{.absolute = 0.01 * double{std::ranges::max(alone | green)}}));
    }
}

}
