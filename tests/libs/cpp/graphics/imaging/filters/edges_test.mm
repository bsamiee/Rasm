#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <span>
#include <vector>

#include "metal/image.hpp"
#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/filters/edges.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/lowering.h"
#include "graphics/shading/fields/values.h"
}

namespace imaging {

namespace {

using test::metal::Operation_stage;

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto line_of(packed_float4 color, float width, float alignment = 0.0F) -> imaging_contour_line {
    return {.color = color, .width = width, .meters = 0.0F, .alignment = alignment, .wobble = 0.0F, .breaks = 0.0F, .spacing = 0.0F, .seed = 0U};
}

auto lines(std::span<const imaging_contour_stroke> strokes, std::span<const imaging_contour_mark> marks, float kept = 1.0F) -> imaging_contours {
    return {
        .strokes = strokes.data(),
        .stroke_count = strokes.size(),
        .marks = marks.data(),
        .mark_count = marks.size(),
        .sheet = {.lens = {}, .canvas = {}, .paper = {0.0F, 0.0F, 1.0F, 1.0F}, .kept = kept}
    };
}

auto following(imaging_contour_line& line, const field_node& node, const field_control& control) -> std::vector<std::max_align_t> {
    const field_graph graph{.fields = &node, .field_count = 1U, .controls = &control, .control_count = 1U};
    const auto lower = [&](std::span<std::max_align_t> chain) {
        const field_storage storage{.record = &line, .bytes = chain.data(), .capacity = chain.size_bytes()};
        const auto answer = field_graph_lower(&graph, &storage);
        REQUIRE(answer.refusal == field_refusal_none);
        return answer.bytes;
    };
    std::vector<std::max_align_t> chain(lower({}) / sizeof(std::max_align_t) + 1U);
    lower(chain);
    return chain;
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A bank of filters answers with its strongest filter or the root of the sum of their squares", "[gpu][optics]") {
    const auto [strongest, expected] = GENERATE(table<std::uint32_t, float>({{0U, 10.0F}, {1U, 8.0F}}));
    CAPTURE(strongest);
    constexpr NSUInteger side = 7;
    constexpr NSUInteger middle = side / 2;
    constexpr auto taps = 9UZ;
    with_image(side, side, [&](const Image& image) {
        const auto dot = image.plane(side, side, [](NSUInteger x, NSUInteger y) static {
            const float light = x == middle && y == middle ? 1.0F : 0.0F;
            return std::array{light, light, light, 1.0F};
        });
        const imaging_edge_filters filters{
            .window = {.width = 3U, .height = 3U, .origin_x = -1, .origin_y = -1, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp},
            .count = 2U,
            .strongest = strongest,
            .gain = 2.0F
        };
        std::array<float, 2 * taps> weights{};
        std::ranges::fill(weights | std::views::take(taps), 3.0F);
        std::ranges::fill(weights | std::views::drop(taps), -4.0F);
        const auto actual = image.pass(
            {.entry = "imaging_edge_response",
                .buffers = {{.index = 0, .buffer = image.uniform(filters)}, {.index = 2, .buffer = checked(image.gpu.upload(weights))}},
                .textures = {{.index = 1, .texture = dot}},
                .threadgroup = MTLSizeMake(4, 2, 1)});
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger y, const auto& texel) {
            CAPTURE(x, y);
            const bool near = x + 1 >= middle && x <= middle + 1 && y + 1 >= middle && y <= middle + 1;
            const float answer = near ? expected : 0.0F;
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(std::array{answer, answer, answer, 1.0F}, test::Tolerance{1e-5}));
        });
    });
}

TEST_CASE("A traced edge is one pixel wide and goes on where it fades, as far as its rounds reach", "[gpu][optics]") {
    const auto [rounds, whole] = GENERATE(table<std::uint32_t, bool>({{0U, false}, {4U, true}}));
    CAPTURE(rounds);
    const Operation_stage stage{32U, 48U};
    const auto scene = stage.plane([](std::uint32_t x, std::uint32_t y) static {
        const float level = x < 16U ? 0.0F : 0.6F - 0.45F * static_cast<float>(y) / 47.0F;
        return std::array{level, level, level, 1.0F};
    });
    const imaging_edge_trace trace{.source = {.measure = imaging_measure_red, .light = {}}, .deviation = 1.0F, .low = 0.1F, .high = 0.4F, .rounds = rounds};
    const auto edges = stage.picture(imaging_edge_trace_plan, trace, imaging_edge_trace_role_edges, {{.role = imaging_edge_trace_role_scene, .object = scene}});
    const auto marked = [&](std::uint32_t row) { return std::ranges::count_if(edges | std::views::drop(row * 32U) | std::views::take(32U), [](const auto& texel) static { return texel[0] > 0.5F; }); };
    CHECK(marked(4U) == 1);
    CHECK(marked(44U) == (whole ? 1 : 0));
}

TEST_CASE("A line along a mask is as wide as the field its width follows, here the depth of its mark, over the share kept of a picture", "[gpu][filters]") {
    const float kept = GENERATE(0.0F, 0.375F, 1.0F);
    CAPTURE(kept);
    constexpr std::uint32_t width = 11U;
    constexpr std::uint32_t spine = 5U;
    const auto meters = [](std::uint32_t y) static { return static_cast<float>(y + 1U); };
    const Operation_stage stage{width, 4U};
    const auto mask = stage.plane([](std::uint32_t x, std::uint32_t) static { return std::array{x == spine ? 0.8F : 0.2F, 0.0F, 0.0F, 1.0F}; });
    const auto depth = stage.plane([&](std::uint32_t, std::uint32_t y) { return std::array{meters(y), 0.0F, 0.0F, 1.0F}; });
    const auto under = stage.plane([](std::uint32_t, std::uint32_t) static { return std::array{0.0F, 1.0F, 0.0F, 1.0F}; });
    const field_ramp ahead{.shape = field_ramp_shape_linear, .past = field_repeat_continued, .basis = field_basis_site, .start = {}, .end = {0.0F, 0.0F, 1.0F}};
    const field_node node{.type = field_kind_ramp, .control_count = 0U, .record = &ahead, .controls = nullptr};
    const field_control control{
        .response = {}, .field = 1U, .lane = field_lane_x, .reach = field_reach_texel, .offset = offsetof(imaging_contour_line, width), .lanes = 1U, .scalar = parameter_scalar_float32
    };
    auto line = line_of({1.0F, 0.0F, 0.0F, 1.0F}, 4.0F);
    const auto chain = following(line, node, control);
    const std::array strokes{imaging_contour_stroke{.line = line, .marks = 1U, .fields = chain.data()}};
    const std::array marks{imaging_contour_mark{.kind = imaging_contour_kind_mask, .limit = 0.5F}};
    const auto actual = stage.picture(imaging_contours_plan,
        lines(strokes, marks, kept),
        imaging_contour_role_drawing,
        {{.role = imaging_contour_role_depth, .object = depth}, {.role = imaging_contour_role_under, .object = under}, {.role = imaging_contour_role_guide, .object = mask}});
    std::ranges::for_each(std::views::indices(static_cast<std::uint32_t>(actual.size())), [&](std::uint32_t at) {
        const auto x = at % width;
        const auto y = at / width;
        CAPTURE(x, y);
        const float distance = std::abs(static_cast<float>(x) - static_cast<float>(spine));
        const float half = 0.5F * meters(y);
        const float ink = std::clamp(std::min(half, distance + 0.5F) - std::max(-half, distance - 0.5F), 0.0F, 1.0F);
        const float paper = kept * (1.0F - ink);
        CHECK_THAT(actual[at], Catch::Matchers::RangeEquals(std::array{ink, paper, 0.0F, ink + paper}, test::Tolerance{1e-5}));
    });
}

TEST_CASE("A stroke keeps what it marks from the strokes after it", "[gpu][filters]") {
    constexpr std::array red{1.0F, 0.0F, 0.0F, 1.0F};
    constexpr std::array green{0.0F, 1.0F, 0.0F, 1.0F};
    constexpr std::array paper{0.0F, 0.0F, 1.0F, 1.0F};
    const Operation_stage stage{9U, 1U};
    const auto lit = [&](std::uint32_t other) { return stage.plane([=](std::uint32_t x, std::uint32_t) { return std::array{x == 2U || x == other ? 1.0F : 0.0F, 0.0F, 0.0F, 1.0F}; }); };
    const std::array strokes{
        imaging_contour_stroke{.line = line_of({1.0F, 0.0F, 0.0F, 1.0F}, 1.0F), .marks = 1U, .fields = nullptr},
        imaging_contour_stroke{.line = line_of({0.0F, 1.0F, 0.0F, 1.0F}, 1.0F), .marks = 1U, .fields = nullptr}
    };
    constexpr std::array marks{imaging_contour_mark{.kind = imaging_contour_kind_mask, .limit = 0.5F}, imaging_contour_mark{.kind = imaging_contour_kind_mask, .limit = 0.5F}};
    const auto actual = stage.picture(imaging_contours_plan,
        lines(strokes, marks),
        imaging_contour_role_drawing,
        {{.role = imaging_contour_role_guide, .object = lit(2U)}, {.role = imaging_contour_role_guide + 1U, .object = lit(6U)}});
    CHECK(actual == std::vector{paper, paper, red, paper, paper, paper, green, paper, paper});
}

TEST_CASE("A stroke follows what identities of any format, creases and silhouettes part, on the side of the edge it is laid on", "[gpu][filters]") {
    constexpr std::uint32_t width = 8U;
    const auto [kind, parting] = GENERATE(table<imaging_contour_kind, std::uint32_t>(
        {{imaging_contour_kind_fraction, 2U}, {imaging_contour_kind_unsigned, 2U}, {imaging_contour_kind_signed, 2U}, {imaging_contour_kind_crease, 4U}, {imaging_contour_kind_silhouette, 6U}}));
    const auto alignment = GENERATE(-1.0F, 0.0F, 1.0F);
    CAPTURE(kind, parting, alignment);
    const Operation_stage stage{width, 1U};
    const auto numbered = [&](MTLPixelFormat format) {
        MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:width height:1U mipmapped:NO];
        descriptor.storageMode = MTLStorageModeShared;
        const id<MTLTexture> made = [stage.device newTextureWithDescriptor:descriptor];
        constexpr std::array<std::int32_t, width> numbers{7, 7, 9, 9, 9, 9, 9, 9};
        [made replaceRegion:MTLRegionMake2D(0U, 0U, width, 1U) mipmapLevel:0U withBytes:numbers.data() bytesPerRow:sizeof(numbers)];
        return made;
    };
    const auto depth = stage.plane([](std::uint32_t x, std::uint32_t) static { return std::array{x < 6U ? 1.0F : 3.0F, 0.0F, 0.0F, 1.0F}; });
    const auto guide = [&]() -> id<MTLTexture> {
        switch (kind) {
        case imaging_contour_kind_mask:
        case imaging_contour_kind_fraction:
            return stage.plane([](std::uint32_t x, std::uint32_t) static { return std::array{x < 2U ? 0.25F : 0.5F, 0.0F, 0.0F, 1.0F}; });
        case imaging_contour_kind_unsigned:
            return numbered(MTLPixelFormatR32Uint);
        case imaging_contour_kind_signed:
            return numbered(MTLPixelFormatR32Sint);
        case imaging_contour_kind_crease:
            return stage.plane([](std::uint32_t x, std::uint32_t) static { return std::array{x < 4U ? 0.0F : 1.0F, 0.0F, x < 4U ? 1.0F : 0.0F, 0.0F}; });
        case imaging_contour_kind_silhouette:
            return depth;
        }
    }();
    const std::array strokes{imaging_contour_stroke{.line = line_of({1.0F, 0.0F, 0.0F, 1.0F}, 2.0F, alignment), .marks = 1U, .fields = nullptr}};
    const std::array marks{imaging_contour_mark{.kind = kind, .limit = kind == imaging_contour_kind_crease ? 1.0F : 0.1F}};
    const auto actual = stage.picture(
        imaging_contours_plan, lines(strokes, marks), imaging_contour_role_drawing, {{.role = imaging_contour_role_depth, .object = depth}, {.role = imaging_contour_role_guide, .object = guide}});
    const auto first = static_cast<float>(parting) - 1.0F + alignment;
    std::ranges::for_each(std::views::indices(width), [&](std::uint32_t x) {
        CAPTURE(x);
        const float ink = static_cast<float>(x) >= first && static_cast<float>(x) <= first + 1.0F ? 1.0F : 0.0F;
        CHECK_THAT(actual[x], Catch::Matchers::RangeEquals(std::array{ink, 0.0F, 1.0F - ink, 1.0F}, test::Tolerance{1e-5}));
    });
}

TEST_CASE("A stroke over two pictures of one kind follows the edges of both", "[gpu][filters]") {
    const Operation_stage stage{8U, 1U};
    const auto parted = [&](std::uint32_t parting) { return stage.plane([=](std::uint32_t x, std::uint32_t) { return std::array{x < parting ? 0.25F : 0.5F, 0.0F, 0.0F, 1.0F}; }); };
    const std::array strokes{imaging_contour_stroke{.line = line_of({1.0F, 0.0F, 0.0F, 1.0F}, 2.0F), .marks = 2U, .fields = nullptr}};
    constexpr std::array marks{imaging_contour_mark{.kind = imaging_contour_kind_fraction, .limit = 0.0F}, imaging_contour_mark{.kind = imaging_contour_kind_fraction, .limit = 0.0F}};
    const auto actual = stage.picture(imaging_contours_plan,
        lines(strokes, marks),
        imaging_contour_role_drawing,
        {{.role = imaging_contour_role_guide, .object = parted(2U)}, {.role = imaging_contour_role_guide + 1U, .object = parted(6U)}});
    const auto inked = actual | std::views::transform([](const auto& texel) static { return texel[0]; });
    CHECK_THAT(inked, Catch::Matchers::RangeEquals(std::array{0.0F, 1.0F, 1.0F, 0.0F, 0.0F, 1.0F, 1.0F, 0.0F}, test::Tolerance{1e-5}));
}

}
