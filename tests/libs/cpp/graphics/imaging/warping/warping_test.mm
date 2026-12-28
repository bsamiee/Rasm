#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <vector>

#include "graphics/shading/parameter.h"
#include "metal/image.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/warping/poses.h"
#include "graphics/imaging/warping/resampling.h"
#include "graphics/imaging/warping/strokes.h"
}

namespace imaging {

// --- [TYPES] ---------------------------------------------------------------------------

struct alignas(sizeof(metal_step_header)) Moved_twice {
    Warp_sampling sampling;
    alignas(sizeof(metal_step_header)) metal_step_header header{.stride = sizeof(Moved_twice) - offsetof(Moved_twice, header), .reserved = {}};
    Warp_moment moment{.weight = 1.0F, .reserved = {}};
    std::array<Instruction<Warp_homography>, 2> maps;
};

struct alignas(sizeof(metal_step_header)) Shown_moment {
    metal_step_header header{.stride = sizeof(Shown_moment), .reserved = {}};
    Warp_moment moment;
    Instruction<Warp_homography> map;
};

struct alignas(sizeof(metal_step_header)) Exposed_twice {
    Warp_sampling sampling;
    alignas(sizeof(metal_step_header)) std::array<Shown_moment, 2> moments;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto homography = [](std::array<packed_float4, 4> rows) static {
    return Instruction<Warp_homography>{
        .parameters = {.map = {.share = {.coverage = {}, .value = 1.0F, .least = 1.0F}, .kind = warp_map_code_homography, .reserved = 0U}, .matrix = {.rows = {rows[0], rows[1], rows[2], rows[3]}}}
    };
};

constexpr auto shifted = [](float right) static { return homography({{{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {right, 0, 0, 1}}}); };

constexpr auto sampled = [](metal_wrap_mode_code wrap, std::uint32_t moments) static {
    return Warp_sampling{
        .share = {.coverage = {}, .value = 1.0F, .least = 1.0F},
        .softened = {},
        .sampling = metal_sampling_code_linear,
        .reach = 1,
        .across = wrap,
        .down = wrap,
        .axis = {0.5F, 0.5F},
        .motion_across = {1, 0},
        .motion_down = {0, 1},
        .sides = warp_sides_both,
        .taps = 64U,
        .moments = moments,
        .frames = 0U,
        .absent = -7.0F
    };
};

constexpr auto resampled = [](const Image& image, id<MTLTexture> source, Warp_content content, const auto& record) static {
    const std::vector<test::metal::Function_constant> constants{
        {.index = warp_constant_content, .value = content}, {.index = warp_constant_placed, .value = 0U}, {.index = warp_constant_delayed, .value = 0U}
    };
    return image.pass("imaging_warp", {source}, {image.uniform(record)}, {}, {}, constants);
};

constexpr auto warped = [](const Image& image, id<MTLTexture> source, Warp_content content, metal_wrap_mode_code wrap, std::array<Instruction<Warp_homography>, 2> maps) static {
    return resampled(image, source, content, Moved_twice{.sampling = sampled(wrap, 1U), .maps = maps});
};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A picture one map pushes past its edge and the next brings back stays whole", "[gpu][warp]") {
    with_image(16, 4, [](const Image& image) static {
        const auto ramp = [](NSUInteger x, NSUInteger y) static { return std::array{static_cast<float>(x) / 16.0F, static_cast<float>(y) / 4.0F, 0.5F, 1.0F}; };
        const auto source = image.plane(image.extent.width, image.extent.height, ramp);
        image.each_pixel(warped(image, source, warp_content_averaged, metal_wrap_mode_code_clamp, {shifted(40), shifted(-40)}), [&](NSUInteger x, NSUInteger y, const auto& texel) {
            CAPTURE(x, y);
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(ramp(x, y), test::Tolerance{.absolute = 1e-4}));
        });
    });
}

TEST_CASE("Two moments of an exposure share the light by their weights", "[gpu][warp]") {
    constexpr NSUInteger width = 16;
    with_image(width, 2, [](const Image& image) static {
        const auto level = [](NSUInteger x) static { return static_cast<float>((x * 7U) % width) / static_cast<float>(width); };
        const auto source = image.plane(width, 2, [&](NSUInteger x, NSUInteger) { return std::array{level(x), 0.0F, 0.0F, 1.0F}; });
        const Exposed_twice record{
            .sampling = sampled(metal_wrap_mode_code_clamp, 2U), .moments = {{{.moment = {.weight = 1.0F}, .map = shifted(0)}, {.moment = {.weight = 3.0F}, .map = shifted(4)}}}
        };
        image.each_pixel(resampled(image, source, warp_content_averaged, record), [&](NSUInteger x, NSUInteger y, const auto& texel) {
            CAPTURE(x, y);
            CHECK_THAT(texel[0], Catch::Matchers::WithinAbs((level(x) + (3.0F * level(std::min(x + 4U, width - 1U)))) / 4.0F, 1e-4));
            CHECK_THAT(texel[3], Catch::Matchers::WithinAbs(1.0, 1e-4));
        });
    });
}

TEST_CASE("Normals turn with the picture that holds them", "[gpu][warp]") {
    with_image(8, 8, [](const Image& image) static {
        const auto quarter = homography({{{0, 1, 0, 0}, {-1, 0, 0, 0}, {0, 0, 1, 0}, {8, 0, 0, 1}}});
        const auto turned = warped(image, image.solid({0.6F, 0.0F, 0.8F, 1.0F}, 8, 8), warp_content_normal, metal_wrap_mode_code_clamp, {quarter, shifted(0)});
        image.each_pixel(turned, [&](NSUInteger x, NSUInteger y, const auto& texel) {
            CAPTURE(x, y);
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(std::array{0.0F, 0.6F, 0.8F, 1.0F}, test::Tolerance{.absolute = 1e-4}));
        });
    });
}

TEST_CASE("Depth keeps its own numbers and states where it has none", "[gpu][warp]") {
    with_image(8, 2, [](const Image& image) static {
        const auto depth = [](NSUInteger x, NSUInteger) static { return std::array{x < 5U ? 2.0F : 90.0F, 0.0F, 0.0F, 1.0F}; };
        const auto moved = warped(image, image.plane(8, 2, depth), warp_content_exact, metal_wrap_mode_code_black, {shifted(2.4F), shifted(0)});
        image.each_pixel(moved, [&](NSUInteger x, NSUInteger y, const auto& texel) {
            CAPTURE(x, y);
            CHECK_THAT(texel[0], Catch::Matchers::WithinULP(x > 5U ? -7.0F : x < 3U ? 2.0F : 90.0F, 0));
        });
    });
}

TEST_CASE("A push moves what it touches and leaves what is frozen", "[gpu][warp]") {
    const auto frozen = GENERATE(0.0F, 1.0F);
    CAPTURE(frozen);
    with_image(9, 9, [frozen](const Image& image) {
        const Warp_brushwork brushwork{.width = 9U, .height = 9U, .count = 1U, .kept = 1.0F};
        const Warp_stroke push{.center = {0.5F, 0.5F}, .travel = {0.25F, -0.125F}, .radius = 0.4F, .falloff = 2.0F, .restored = 1.0F};
        const auto ways = image.pass("imaging_warp_strokes", {image.solid({0.5F, 0.5F, 0, 1}, 9, 9), image.solid({frozen, 0, 0, 1})}, {image.uniform(brushwork), image.uniform(push)});
        const auto center = ways[(4U * 9U) + 4U];
        const auto corner = ways.front();
        CHECK_THAT((std::array{center[0], center[1]}), Catch::Matchers::RangeEquals(frozen > 0.0F ? std::array{0.5F, 0.5F} : std::array{-0.25F, 0.125F}, test::Tolerance{.absolute = 1e-5}));
        CHECK_THAT((std::array{corner[0], corner[1]}), Catch::Matchers::RangeEquals(std::array{0.5F, 0.5F}, test::Tolerance{.absolute = 1e-5}));
    });
}

TEST_CASE("Four corners reach four others, and folded ones are refused", "[warp]") {
    const Warp_corners facade{.places = {{12, 30}, {220, 8}, {240, 190}, {4, 170}}};
    const Warp_corners upright{.places = {{0, 0}, {256, 0}, {256, 192}, {0, 192}}};
    const auto pinned = warp_pinned(facade, upright);
    REQUIRE(pinned.fits == 1U);
    std::ranges::for_each(std::views::zip(facade.places, upright.places), [&](const auto& pair) {
        const auto& [from, to] = pair;
        const auto along = [&](float x, float y, float w) { return (from.x * x) + (from.y * y) + w; };
        const float depth = along(pinned.matrix.rows[0].w, pinned.matrix.rows[1].w, pinned.matrix.rows[3].w);
        CHECK_THAT(along(pinned.matrix.rows[0].x, pinned.matrix.rows[1].x, pinned.matrix.rows[3].x) / depth, Catch::Matchers::WithinAbs(to.x, 1e-2));
        CHECK_THAT(along(pinned.matrix.rows[0].y, pinned.matrix.rows[1].y, pinned.matrix.rows[3].y) / depth, Catch::Matchers::WithinAbs(to.y, 1e-2));
    });
    const Warp_corners crossed{.places = {{0, 0}, {256, 192}, {256, 0}, {0, 192}}};
    CHECK(warp_pinned(facade, crossed).fits == 0U);
}

}
