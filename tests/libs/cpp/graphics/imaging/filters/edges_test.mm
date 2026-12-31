#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <span>
#include <vector>

#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include "graphics/imaging/filters/edges.h"
#include "graphics/imaging/masks/chains.hxx"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/values.h"
#include "metal/bindings.hxx"
#include "metal/operation.hxx"
#include "testing/tolerance.hxx"

namespace imaging {

namespace {

using test::metal::Operation_stage;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array red{1.0F, 0.0F, 0.0F, 1.0F};
constexpr std::array green{0.0F, 1.0F, 0.0F, 1.0F};
constexpr std::array paper{0.0F, 0.0F, 1.0F, 1.0F};

// --- [FIXTURES] ------------------------------------------------------------------------

auto lines(std::span<const imaging_contour_stroke> strokes, std::span<const imaging_contour_mark> marks, float kept = 1.0F) -> imaging_contours {
    return {.strokes = strokes.data(), .stroke_count = strokes.size(), .marks = marks.data(), .mark_count = marks.size(), .sheet = {.paper = {0.0F, 0.0F, 1.0F, 1.0F}, .kept = kept}};
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A line along a mask is as wide as the field its width follows, here the depth of its mark, over the share kept of a picture", "[gpu][filters]") {
    constexpr float kept = 0.375F;
    constexpr std::uint32_t width = 11U;
    constexpr std::uint32_t spine = 5U;
    test::metal::with_stage(width, 4U, [](const Operation_stage& stage) static {
        const auto meters = [](std::uint32_t y) static { return static_cast<float>(y + 1U); };
        const auto mask = stage.plane([](std::uint32_t x, std::uint32_t) static { return std::array{x == spine ? 0.8F : 0.2F, 0.0F, 0.0F, 1.0F}; });
        const auto depth = stage.plane([&](std::uint32_t, std::uint32_t y) { return std::array{meters(y), 0.0F, 0.0F, 1.0F}; });
        const field_ramp ahead{.shape = field_ramp_shape_linear, .past = field_repeat_continued, .basis = field_basis_site, .start = {}, .end = {.z = 1.0F}};
        imaging_contour_line line{.color = {1.0F, 0.0F, 0.0F, 1.0F}, .width = 4.0F};
        const auto chain = controlled(line, offsetof(imaging_contour_line, width), ahead);
        const std::array strokes{imaging_contour_stroke{.line = line, .marks = 1U, .fields = chain.data()}};
        constexpr std::array marks{imaging_contour_mark{.kind = imaging_contour_kind_mask, .limit = 0.5F}};
        const auto actual = stage.picture(imaging_contours_plan,
            lines(strokes, marks, kept),
            imaging_contour_role_drawing,
            {{.role = imaging_contour_role_depth, .object = depth}, {.role = imaging_contour_role_under, .object = stage.solid(green)}, {.role = imaging_contour_role_guide, .object = mask}});
        stage.each_pixel(actual, [&](std::uint32_t x, std::uint32_t y, const std::array<float, 4>& pixel) {
            CAPTURE(x, y);
            const float distance = std::abs(static_cast<float>(x) - static_cast<float>(spine));
            const float half = 0.5F * meters(y);
            const float ink = std::clamp(std::min(half, distance + 0.5F) - std::max(-half, distance - 0.5F), 0.0F, 1.0F);
            const float left = kept * (1.0F - ink);
            CHECK_THAT(pixel, Catch::Matchers::RangeEquals(std::array{ink, left, 0.0F, ink + left}, test::Tolerance{.absolute = 1e-5}));
        });
    });
}

TEST_CASE("A stroke follows all of its marks and keeps them from the strokes after it", "[gpu][filters]") {
    const bool apart = GENERATE(false, true);
    CAPTURE(apart);
    test::metal::with_stage(9U, 1U, [&](const Operation_stage& stage) {
        const auto lit = [&](std::uint32_t other) { return stage.plane([=](std::uint32_t x, std::uint32_t) { return std::array{x == 2U || x == other ? 1.0F : 0.0F, 0.0F, 0.0F, 1.0F}; }); };
        const std::array strokes{
            imaging_contour_stroke{.line = {.color = {1.0F, 0.0F, 0.0F, 1.0F}, .width = 1.0F}, .marks = apart ? 1U : 2U},
            imaging_contour_stroke{.line = {.color = {0.0F, 1.0F, 0.0F, 1.0F}, .width = 1.0F}, .marks = 1U}
        };
        constexpr imaging_contour_mark lamps{.kind = imaging_contour_kind_mask, .limit = 0.5F};
        constexpr std::array marks{lamps, lamps};
        const auto actual = stage.picture(imaging_contours_plan,
            lines(std::span{strokes}.first(apart ? 2U : 1U), marks),
            imaging_contour_role_drawing,
            test::metal::supplied(imaging_contour_role_guide, std::array{lit(2U), lit(6U)}));
        CHECK(actual == std::vector{paper, paper, red, paper, paper, paper, apart ? green : red, paper, paper});
    });
}

}
