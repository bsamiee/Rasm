#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <ranges>
#include <utility>
#include <vector>

#include "../image.hpp"

extern "C" {
#include "graphics/imaging/finish/enhancement.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("The detail pyramid adds each level's band at its own gain down the deepest pyramid", "[gpu][finish]") {
    constexpr std::size_t depth = 14;

    struct Pyramid {
        Detail_pyramid tone;
        std::array<Instruction<Detail_level>, depth> levels;
    };

    static_assert(offsetof(Pyramid, levels) == 32);
    const Image image{.extent = MTLSizeMake(4, 4, 1)};
    const auto pictures = std::views::iota(1UZ, depth + 1) | std::views::transform([&](std::size_t level) {
        const float gray = 0.8F - (0.05F * static_cast<float>(level));
        return image.plane(std::to_array({std::array{gray, gray, gray, 1.0F}}), 1);
    }) | std::ranges::to<std::vector>();
    const Pyramid pyramid{
        .tone = {.luminance = {.x = 0.25F, .y = 0.5F, .z = 0.25F}, .edge = 1000, .shadows = 1, .highlights = 1, .levels = depth}, .levels = [&]<std::size_t... Level>(std::index_sequence<Level...>) {
            return std::array{Instruction<Detail_level>{
                .header = {.stride = sizeof(Instruction<Detail_level>), .reserved = {}},
                .parameters = {.picture = {.handle = pictures[Level].gpuResourceID._impl}, .gain = 1 + (static_cast<float>(Level + 1) / static_cast<float>(depth))}
            }...};
        }(std::make_index_sequence<depth>{})
    };
    const auto actual = test::metal::rgba32f_pass(image.gpu,
        {.entry = "detail_pyramid",
            .grid = image.extent,
            .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{pyramid}))}, {.index = 1, .buffer = checked(image.gpu.upload(std::array{metal_grid_origin{}}))}},
            .textures = {{.index = 1, .texture = image.plane(std::vector(16UZ, std::array{0.8F, 0.8F, 0.8F, 1.0F}), 4)}},
            .indirect_resources = {pictures.begin(), pictures.end()}});
    std::ranges::for_each(actual, [](const std::array<float, 4>& texel) static {
        CHECK_THAT(texel[0], Catch::Matchers::WithinAbs(1.175, 1e-5));
        CHECK_THAT(texel[1], Catch::Matchers::WithinAbs(1.175, 1e-5));
        CHECK_THAT(texel[2], Catch::Matchers::WithinAbs(1.175, 1e-5));
        CHECK(texel[3] == 1.0F);
    });
}

}
