#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <numbers>
#include <ranges>
#include <string>
#include <utility>
#include <vector>

#include "graphics/scheduling/plan.hpp"
#include "metal/image.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/warping/resampling.h"
#include "graphics/imaging/warping/strokes.h"
}

namespace imaging {
namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RECORDS]

auto padded(const auto&... parts) -> std::vector<std::byte> {
    constexpr auto alignment = sizeof(metal_step_header);
    auto bytes = graphics::scheduling::Record{parts...}.bytes;
    bytes.resize((bytes.size() + alignment - 1U) / alignment * alignment);
    return bytes;
}

auto stepped(const auto&... parts) -> std::vector<std::byte> {
    const auto body = padded(parts...);
    return padded(metal_step_header{.stride = static_cast<std::uint32_t>(sizeof(metal_step_header) + body.size()), .reserved = {}}, body);
}

auto chained(const auto&... maps) -> std::vector<std::byte> { return stepped(stepped(maps)...); }

constexpr auto map_of(warp_map_code kind, warp_edge edge = warp_edge_open) -> Warp_map { return {.kind = kind, .share = 1.0F, .across = edge, .down = edge, .fields = 0U}; }

auto listed(warp_map_code kind, const auto& rows) -> std::vector<std::byte> { return padded(padded(Warp_rows{.map = map_of(kind), .count = static_cast<std::uint32_t>(rows.size())}), rows); }

constexpr auto homography(std::array<packed_float4, 4> rows, warp_edge edge = warp_edge_open) -> Warp_homography {
    return {.map = map_of(warp_map_code_homography, edge), .matrix = {.rows = {rows[0], rows[1], rows[2], rows[3]}}};
}

constexpr auto shifted(float right, float down = 0.0F, warp_edge edge = warp_edge_open) -> Warp_homography {
    return homography({{{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {right, down, 0, 1}}}, edge);
}

auto through_a_fisheye(std::uint32_t side, float heading) -> Warp_lens {
    constexpr float quarter = std::numbers::pi_v<float> / 2.0F;
    return {
        .map = map_of(warp_map_code_lens),
        .output = {.kind = shading_camera_projection_fisheye, .width = side, .height = side, .size = {quarter, quarter}, .sweep = quarter},
        .input = {.kind = shading_camera_projection_rectilinear, .width = side, .height = side, .size = {1.0F, 1.0F}, .sweep = quarter},
        .turn = {0.0F, std::sin(0.5F * heading), 0.0F, std::cos(0.5F * heading)}
    };
}

constexpr Warp_sampling clamped{
    .sampling = metal_sampling_code_linear,
    .reach = 1,
    .across = metal_wrap_mode_code_clamp,
    .down = metal_wrap_mode_code_clamp,
    .share = 1.0F,
    .axis = {0.5F, 0.5F},
    .taps = 256U,
    .moments = 1U,
    .frames = 1U,
    .interval = 0.5F
};

// --- [PASSES]

auto warped(const Image& image, id<MTLTexture> picture, const std::vector<std::byte>& moment, std::vector<id<MTLAllocation>> reads = {}) -> std::vector<std::array<float, 4>> {
    reads.push_back(picture);
    return image.pass(
        {.entry = "imaging_warp",
            .buffers =
                {{.index = 0, .buffer = checked(image.gpu.upload(padded(padded(clamped), moment)))},
                    {.index = 1, .buffer = image.uniform(Warp_frame{.picture = std::bit_cast<metal_table_texture>(picture.gpuResourceID)})}},
            .indirect_resources = std::move(reads),
            .constants = {{.index = warp_constant_contents, .value = std::uint32_t{warp_content_color}}, {.index = warp_constant_followed, .value = false}}});
}

auto traced(
    const Image& image, std::string entry, const auto& settings, const std::vector<std::byte>& moment, const Warp_sampling& sampling = clamped, std::vector<test::metal::Texture_binding> optional = {})
    -> std::vector<std::array<float, 4>> {
    return image.pass(
        {.entry = std::move(entry),
            .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(padded(padded(sampling), moment)))}, {.index = 1, .buffer = image.uniform(settings)}},
            .textures = std::move(optional),
            .constants = {{.index = warp_constant_followed, .value = false}}});
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A picture one map pushes past its edge comes back whole, unless that map ends at its edge", "[gpu][warp]") {
    const auto edge = GENERATE(warp_edge_open, warp_edge_black);
    CAPTURE(edge);
    with_image(16, 4, [edge](const Image& image) {
        const auto ramp = [](NSUInteger x, NSUInteger y) static { return std::array{static_cast<float>(x) / 16.0F, static_cast<float>(y) / 4.0F, 0.5F, 1.0F}; };
        const auto shown = warped(image, image.plane(16, 4, ramp), chained(shifted(6, 0, edge), shifted(-6)));
        image.each_pixel(shown, [&](NSUInteger x, NSUInteger y, const auto& texel) {
            CAPTURE(x, y);
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(edge == warp_edge_black && x >= 10U ? std::array<float, 4>{} : ramp(x, y), test::Tolerance{.absolute = 1e-4}));
        });
    });
}

TEST_CASE("An exchanged map holds the place each pixel shows in shares from the lower left, as other programs read one", "[gpu][warp]") {
    constexpr float width = 24;
    constexpr float height = 16;
    with_image(24, 16, [](const Image& image) static {
        image.each_pixel(traced(image, "imaging_warp_places", Warp_placement{.exchanged = 1U}, chained(shifted(3, 2))), [](NSUInteger x, NSUInteger y, const auto& place) static {
            CAPTURE(x, y);
            const auto right = std::min(static_cast<float>(x) + 3.5F, width - 0.5F) / width;
            const auto below = std::min(static_cast<float>(y) + 2.5F, height - 0.5F) / height;
            CHECK_THAT(place, Catch::Matchers::RangeEquals(std::array{right, 1.0F - below, 0.0F, 1.0F}, test::Tolerance{.absolute = 1e-6}));
        });
    });
}

TEST_CASE("Moves read at nearest sampling take each pixel whole", "[gpu][warp]") {
    constexpr NSUInteger width = 8;
    with_image(width, 1, [](const Image& image) static {
        const auto color = [](NSUInteger x) static { return std::array{static_cast<float>(x) / width, 1.0F - static_cast<float>(x * x) / 64.0F, 0.5F, 1.0F}; };
        const auto moves = image.plane(width, 1, [](NSUInteger x, NSUInteger) static { return std::array{x % 2U == 0U ? 1.0F : -1.0F, 0.0F, 0.0F, 1.0F}; });
        const Warp_picture swapped{
            .map = map_of(warp_map_code_picture),
            .reading = warp_reading_offsets,
            .plane = std::bit_cast<metal_table_texture>(moves.gpuResourceID),
            .gain = {.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {0, 0, 0, 1}}},
            .sampling = metal_sampling_code_nearest
        };
        const auto shown = warped(image, image.plane(width, 1, [&](NSUInteger x, NSUInteger) { return color(x); }), chained(swapped), {moves});
        image.each_pixel(shown, [&](NSUInteger x, NSUInteger, const auto& texel) {
            CAPTURE(x);
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(color(x ^ 1U), test::Tolerance{.absolute = 1e-4}));
        });
    });
}

// --- [BOUNDS]

TEST_CASE("The bound of a tile holds what its pixels read through each kind of map, and little more", "[gpu][warp]") {
    constexpr std::uint32_t side = 64;
    constexpr std::uint32_t tile = 32;
    const auto leaning = homography({{{0.8F, 0.1F, 0.02F, 0.001F}, {-0.1F, 0.7F, 0, 0}, {0, 0, 1, 0}, {3, 5, 0, 1}}});
    const std::array strokes{
        Warp_stroke{.center = {0.4F, 0.5F}, .travel = {0.05F, 0.02F}, .radius = 0.2F, .falloff = 2.0F},
        Warp_stroke{.center = {0.5F, 0.6F}, .radius = 0.2F, .turn = -0.5F, .falloff = 2.0F, .frozen = 0.8F},
        Warp_stroke{.center = {0.6F, 0.4F}, .radius = 0.2F, .pressure = 0.4F, .turn = 0.5F, .falloff = 2.0F, .restored = 0.5F}
    };
    const std::vector moments{
        chained(leaning),
        chained(leaning, listed(warp_map_code_strokes, strokes)),
        chained(through_a_fisheye(side, 0.4F)),
        chained(Warp_polar{.map = map_of(warp_map_code_polar), .center = {0.4F, 0.6F}, .radius = 0.4F, .turn = 0.6F, .falloff = 1.0F, .zoom = 0.5F}),
        chained(Warp_polar{.map = map_of(warp_map_code_polar), .center = {0.4F, 0.9F}, .held = {0.0F, 1.0F}, .radius = 0.2F, .swell = 1.0F}),
        chained(Warp_waves{.map = map_of(warp_map_code_waves), .center = {0.3F, 0.4F}, .wavelength = {0.4F, 0.6F}, .amplitude = {0.5F, 1.0F}, .amount = {0.05F, 0.03F}, .decay = 1.0F, .count = 3U}),
        chained(Warp_edges{.map = map_of(warp_map_code_edges), .band = 0.3F, .curl = 0.1F, .pinch = 0.4F}),
        chained(listed(warp_map_code_ripples, std::array{Warp_ripple{.center = {0.3F, 0.4F}, .age = 1.0F, .amplitude = 0.1F, .frequency = 12.0F, .speed = 0.5F, .decay = 2.0F}})),
        chained(listed(warp_map_code_poles, std::array{Warp_pole{.center = {0.25F, 0.3F}, .strength = 0.05F, .circulation = 0.03F, .exponent = 1.0F, .core = 0.1F}}))
    };
    with_image(2, 2, [&](const Image& image) {
        const Warp_regions regions{.tile = tile, .cuts = tile};
        auto sampling = clamped;
        sampling.whole = {.x = side, .y = side};
        std::ranges::for_each(std::views::enumerate(moments), [&](const auto& row) {
            const auto& [map, moment] = row;
            image.each_pixel(traced(image, "imaging_warp_regions", regions, moment, sampling, {{.index = 1, .texture = nil}}), [&](NSUInteger x, NSUInteger y, const auto& read) {
                constexpr float slack = 0.1F;
                const std::array low{static_cast<float>(x * tile), static_cast<float>(y * tile)};
                const auto reach =
                    imaging_warp_reach(&clamped, moment.data(), moment.size(), packed_float2{float{side}, float{side}}, {.low = {low[0], low[1]}, .high = {low[0] + tile, low[1] + tile}});
                const std::array from{reach.source.low.x, reach.source.low.y};
                const std::array to{reach.source.high.x, reach.source.high.y};
                const std::array farthest{reach.farthest.x, reach.farthest.y};
                std::ranges::for_each(std::views::indices(low.size()), [&](std::size_t axis) {
                    CAPTURE(map, x, y, axis);
                    const auto within = [](float edge) static { return std::clamp(edge, 0.0F, float{side}); };
                    CHECK(from[axis] <= within(read[axis]) + slack);
                    CHECK(to[axis] >= within(read[axis + 2U]) - slack);
                    CHECK(farthest[axis] >= within(std::max(low[axis] - read[axis], read[axis + 2U] - low[axis] - tile)) - slack);
                    CHECK((map > 0 || to[axis] - from[axis] <= within(read[axis + 2U]) - within(read[axis]) + 3.0F));
                });
            });
        });
    });
}

TEST_CASE("A part of the result that shows nothing reads nothing, whatever map follows", "[warp]") {
    const auto moment = chained(shifted(-20, 0, warp_edge_black), shifted(3));
    const auto reach = imaging_warp_reach(&clamped, moment.data(), moment.size(), {64.0F, 64.0F}, {.low = {0.0F, 0.0F}, .high = {8.0F, 64.0F}});
    CHECK(reach.source.high.x < reach.source.low.x);
    CHECK((std::array{reach.farthest.x, reach.farthest.y} == std::array{0.0F, 0.0F}));
}

}
