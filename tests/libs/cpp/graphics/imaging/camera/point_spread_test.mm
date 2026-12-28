#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <numbers>
#include <ranges>

#include "metal/image.hpp"
#include "metal/operation.hpp"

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

TEST_CASE("A clear picture hung in the opening leaves the star its blades alone draw", "[gpu][lens]") {
    const auto iris = GENERATE(metal_iris_parameters{.blades = 5, .rotation = 0.2F, .obstruction = 0.3F, .squeeze = 1.33F, .circumradius = 1.0F},
        metal_iris_parameters{.blades = 6, .rotation = 0.2F, .roundness = 1.0F, .obstruction = 0.3F, .squeeze = 1.33F, .circumradius = 1.0F},
        metal_iris_parameters{.blades = 11, .rotation = 0.2F, .roundness = -0.5F, .squeeze = 1.0F, .circumradius = 1.0F},
        metal_iris_parameters{.blades = 10, .rotation = 0.9F, .squeeze = 1.0F, .circumradius = 1.0F, .skew = 0.03F, .play = 0.08F, .seed = 3U},
        metal_iris_parameters{.blades = 9, .rotation = -0.4F, .roundness = 0.7F, .squeeze = 1.33F, .circumradius = 1.0F, .skew = 0.03F, .play = 0.08F, .seed = 7U});
    const auto dispersion = GENERATE(0.0F, 1.0F);
    CAPTURE(iris.blades, iris.roundness, iris.seed, dispersion);
    @autoreleasepool {
        const test::metal::Operation_stage stage{129U, 97U};
        const imaging_diffraction diffraction{.iris = iris, .glass = {.closing = 1.0F}, .radius = 4.0F, .dispersion = dispersion, .gamut = rec709_gamut};
        const auto clear = stage.plane([](std::uint32_t, std::uint32_t) static { return std::array{1.0F, 1.0F, 1.0F, 1.0F}; });
        const auto drawn = stage.picture(imaging_diffraction_plan, diffraction, imaging_diffraction_role_picture, {{.role = imaging_diffraction_role_aperture, .object = clear}});
        const auto alone = stage.picture(imaging_diffraction_plan, diffraction, imaging_diffraction_role_picture);
        const auto peak = std::ranges::max(alone | std::views::transform([](const auto& texel) static { return texel[1]; }));
        std::ranges::for_each(std::views::indices(alone.size()), [&](std::size_t at) {
            CAPTURE(at % stage.size.width, at / stage.size.width);
            CHECK_THAT(drawn[at][1], Catch::Matchers::WithinAbs(alone[at][1], 0.01 * peak));
        });
    }
}

TEST_CASE("Two holes hung in the opening draw fringes one wave of path apart", "[gpu][lens]") {
    constexpr float radius = 20.0F;
    constexpr double apart = 1.0;
    @autoreleasepool {
        const test::metal::Operation_stage stage{128U, 128U};
        const auto holes = stage.plane([&](std::uint32_t x, std::uint32_t y) {
            const auto across = (static_cast<double>(x) + 0.5) / 64.0 - 1.0;
            const auto down = (static_cast<double>(y) + 0.5) / 64.0 - 1.0;
            const auto open = std::abs(std::abs(across) - 0.5 * apart) < 0.05 && std::abs(down) < 0.05 ? 1.0F : 0.0F;
            return std::array{open, open, open, 1.0F};
        });
        const imaging_diffraction diffraction{
            .iris = {.blades = 6, .rotation = 0.0F, .roundness = 1.0F, .obstruction = 0.0F, .squeeze = 1.0F, .circumradius = 1.0F},
            .glass = {.closing = 1.0F},
            .radius = radius,
            .dispersion = 0.0F,
            .gamut = rec709_gamut
        };
        const auto star = stage.picture(imaging_diffraction_plan, diffraction, imaging_diffraction_role_picture, {{.role = imaging_diffraction_role_aperture, .object = holes}});
        const auto light = [&](double fringes) {
            const auto period = 2.0 * std::numbers::pi * double{radius} / (3.8317 * apart);
            return star[std::size_t{64U * 128U + 64U} + static_cast<std::size_t>(std::lround(fringes * period))][1];
        };
        CHECK(light(0.5) < 0.05F * light(0.0));
        CHECK(light(1.0) > 0.7F * light(0.0));
        CHECK(light(1.5) < 0.05F * light(0.0));
    }
}

}
