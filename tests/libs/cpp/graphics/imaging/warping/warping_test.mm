#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <numbers>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/imaging/warping/maps.h"
#include "graphics/imaging/warping/resampling.h"
#include "graphics/imaging/warping/strokes.h"
#include "graphics/scheduling/plan.hxx"
#include "metal/operation.hxx"
#include "testing/tolerance.hxx"

namespace imaging {
namespace {

using test::metal::Operation_stage;
using test::metal::Picture_size;
using test::metal::Supplied;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RECORDS]

auto padded(const auto&... parts) -> std::vector<std::byte> {
    constexpr auto alignment = sizeof(parameter_step);
    auto bytes = graphics::scheduling::Record{parts...}.bytes;
    bytes.resize((bytes.size() + alignment - 1U) / alignment * alignment);
    return bytes;
}

auto stepped(const auto&... parts) -> std::vector<std::byte> {
    const auto body = padded(parts...);
    return padded(parameter_step{.stride = static_cast<std::uint32_t>(sizeof(parameter_step) + body.size()), .reserved = {}}, body);
}

auto chained(const auto&... maps) -> std::vector<std::byte> { return stepped(stepped(maps)...); }

constexpr auto map_of(imaging_warp_map_kind kind, imaging_warp_edge edge = imaging_warp_edge_open) -> imaging_warp_map {
    return {.kind = kind, .share = 1.0F, .across = edge, .down = edge, .fields = 0U};
}

auto listed(imaging_warp_map_kind kind, const auto& rows) -> std::vector<std::byte> {
    return padded(padded(imaging_warp_rows{.map = map_of(kind), .count = static_cast<std::uint32_t>(rows.size())}), rows);
}

constexpr auto homography(std::array<packed_float4, 4> rows, imaging_warp_edge edge = imaging_warp_edge_open) -> imaging_warp_homography {
    return {.map = map_of(imaging_warp_map_kind_homography, edge), .matrix = {.rows = {rows[0], rows[1], rows[2], rows[3]}}};
}

constexpr auto shifted(float right, float down = 0.0F, imaging_warp_edge edge = imaging_warp_edge_open) -> imaging_warp_homography {
    return homography({{{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {right, down, 0, 1}}}, edge);
}

auto through_a_fisheye(std::uint32_t side, float heading) -> imaging_warp_lens {
    constexpr float quarter = std::numbers::pi_v<float> / 2.0F;
    return {
        .map = map_of(imaging_warp_map_kind_lens),
        .output = {.kind = shading_camera_projection_fisheye, .width = side, .height = side, .size = {quarter, quarter}, .sweep = quarter},
        .input = {.kind = shading_camera_projection_rectilinear, .width = side, .height = side, .size = {1.0F, 1.0F}, .sweep = quarter},
        .turn = {0.0F, std::sin(0.5F * heading), 0.0F, std::cos(0.5F * heading)}
    };
}

constexpr imaging_warp_sampling clamped{
    .sampling = shading_texture_filter_linear,
    .reach = 1,
    .across = shading_texture_wrap_clamp,
    .down = shading_texture_wrap_clamp,
    .share = 1.0F,
    .axis = {0.5F, 0.5F},
    .taps = 256U,
    .moments = 1U,
    .frames = 1U,
    .interval = 0.5F
};

// --- [PASSES]

auto chain_over(const Operation_stage& stage, const std::vector<std::byte>& moment [[clang::lifetimebound]]) -> imaging_warp {
    auto sampling = clamped;
    sampling.region = {.right = static_cast<std::int32_t>(stage.size.width), .bottom = static_cast<std::int32_t>(stage.size.height)};
    return {.sampling = sampling, .moments = moment.data(), .bytes = moment.size()};
}

auto drawn(const Operation_stage& stage, const imaging_warp& warp, std::uint32_t role, Picture_size extent, const std::vector<id<MTLResource>>& reached = {}) -> std::vector<std::array<float, 4>> {
    const auto picture = stage.plane(extent);
    const Supplied result{.role = role, .object = picture};
    stage.run(imaging_warp_plan, warp, std::span{&result, 1UZ}, std::span<const Supplied>{}, reached);
    return Operation_stage::texels(picture);
}

auto warped(const Operation_stage& stage, const std::vector<std::byte>& moment, id<MTLTexture> picture, std::vector<id<MTLResource>> reached = {}) -> std::vector<std::array<float, 4>> {
    const imaging_warp_frame frame{.picture = std::bit_cast<shading_texture_table>(picture.gpuResourceID)};
    constexpr auto content = imaging_warp_content_color;
    auto warp = chain_over(stage, moment);
    warp.frames = &frame;
    warp.frame_count = 1U;
    warp.contents = &content;
    warp.plane_count = 1U;
    reached.push_back(picture);
    return drawn(stage, warp, imaging_warp_role_plane, stage.size, reached);
}

auto each_pixel(std::span<const std::array<float, 4>> pixels, std::uint32_t width, std::invocable<std::uint32_t, std::uint32_t, const std::array<float, 4>&> auto visit) -> void {
    std::ranges::for_each(std::views::indices(pixels.size()), [&](std::size_t at) { std::invoke(visit, static_cast<std::uint32_t>(at % width), static_cast<std::uint32_t>(at / width), pixels[at]); });
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A picture one map pushes past its edge comes back whole, unless that map ends at its edge", "[native][gpu][warp]") {
    const auto edge = GENERATE(imaging_warp_edge_open, imaging_warp_edge_black);
    CAPTURE(edge);
    @autoreleasepool {
        const Operation_stage stage{16U, 4U};
        const auto ramp = [](std::uint32_t x, std::uint32_t y) static { return std::array{static_cast<float>(x) / 16.0F, static_cast<float>(y) / 4.0F, 0.5F, 1.0F}; };
        const auto shown = warped(stage, chained(shifted(6, 0, edge), shifted(-6)), stage.plane(ramp));
        each_pixel(shown, stage.size.width, [&](std::uint32_t x, std::uint32_t y, const auto& texel) {
            CAPTURE(x, y);
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(edge == imaging_warp_edge_black && x >= 10U ? std::array<float, 4>{} : ramp(x, y), test::Tolerance{.absolute = 1e-4}));
        });
    }
}

TEST_CASE("An exchanged map holds the place each pixel shows in shares from the lower left, as other programs read one", "[native][gpu][warp]") {
    constexpr float width = 24;
    constexpr float height = 16;
    @autoreleasepool {
        const Operation_stage stage{24U, 16U};
        const auto moment = chained(shifted(3, 2));
        auto warp = chain_over(stage, moment);
        warp.placement.exchanged = 1U;
        each_pixel(drawn(stage, warp, imaging_warp_role_places, stage.size), stage.size.width, [](std::uint32_t x, std::uint32_t y, const auto& place) static {
            CAPTURE(x, y);
            const auto right = std::min(static_cast<float>(x) + 3.5F, width - 0.5F) / width;
            const auto below = std::min(static_cast<float>(y) + 2.5F, height - 0.5F) / height;
            CHECK_THAT(place, Catch::Matchers::RangeEquals(std::array{right, 1.0F - below, 0.0F, 1.0F}, test::Tolerance{.absolute = 1e-6}));
        });
    }
}

TEST_CASE("Moves read at nearest sampling take each pixel whole", "[native][gpu][warp]") {
    constexpr std::uint32_t width = 8;
    @autoreleasepool {
        const Operation_stage stage{width, 1U};
        const auto color = [](std::uint32_t x) static { return std::array{static_cast<float>(x) / width, 1.0F - static_cast<float>(x * x) / 64.0F, 0.5F, 1.0F}; };
        const auto moves = stage.plane([](std::uint32_t x, std::uint32_t) static { return std::array{x % 2U == 0U ? 1.0F : -1.0F, 0.0F, 0.0F, 1.0F}; });
        const imaging_warp_picture swapped{
            .map = map_of(imaging_warp_map_kind_picture),
            .reading = imaging_warp_reading_offsets,
            .plane = std::bit_cast<shading_texture_table>(moves.gpuResourceID),
            .gain = {.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {0, 0, 0, 1}}},
            .sampling = shading_texture_filter_nearest
        };
        const auto shown = warped(stage, chained(swapped), stage.plane([&](std::uint32_t x, std::uint32_t) { return color(x); }), {moves});
        each_pixel(shown, width, [&](std::uint32_t x, std::uint32_t, const auto& texel) {
            CAPTURE(x);
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(color(x ^ 1U), test::Tolerance{.absolute = 1e-4}));
        });
    }
}

// --- [BOUNDS]

TEST_CASE("The bound of a tile holds what its pixels read through each kind of map, and little more", "[native][gpu][warp]") {
    constexpr std::uint32_t side = 64;
    constexpr std::uint32_t tile = 32;
    const auto leaning = homography({{{0.8F, 0.1F, 0.02F, 0.001F}, {-0.1F, 0.7F, 0, 0}, {0, 0, 1, 0}, {3, 5, 0, 1}}});
    const std::array strokes{
        imaging_warp_stroke{.center = {0.4F, 0.5F}, .travel = {0.05F, 0.02F}, .radius = 0.2F, .falloff = 2.0F},
        imaging_warp_stroke{.center = {0.5F, 0.6F}, .radius = 0.2F, .turn = -0.5F, .falloff = 2.0F, .frozen = 0.8F},
        imaging_warp_stroke{.center = {0.6F, 0.4F}, .radius = 0.2F, .pressure = 0.4F, .turn = 0.5F, .falloff = 2.0F, .restored = 0.5F}
    };
    const std::vector moments{
        chained(leaning),
        chained(leaning, listed(imaging_warp_map_kind_strokes, strokes)),
        chained(through_a_fisheye(side, 0.4F)),
        chained(imaging_warp_polar{.map = map_of(imaging_warp_map_kind_polar), .center = {0.4F, 0.6F}, .radius = 0.4F, .turn = 0.6F, .falloff = 1.0F, .zoom = 0.5F}),
        chained(imaging_warp_polar{.map = map_of(imaging_warp_map_kind_polar), .center = {0.4F, 0.9F}, .held = {0.0F, 1.0F}, .radius = 0.2F, .swell = 1.0F}),
        chained(imaging_warp_waves{
            .map = map_of(imaging_warp_map_kind_waves), .center = {0.3F, 0.4F}, .wavelength = {0.4F, 0.6F}, .amplitude = {0.5F, 1.0F}, .amount = {0.05F, 0.03F}, .decay = 1.0F, .count = 3U
        }),
        chained(imaging_warp_edges{.map = map_of(imaging_warp_map_kind_edges), .band = 0.3F, .curl = 0.1F, .pinch = 0.4F}),
        chained(listed(imaging_warp_map_kind_ripples, std::array{imaging_warp_ripple{.center = {0.3F, 0.4F}, .age = 1.0F, .amplitude = 0.1F, .frequency = 12.0F, .speed = 0.5F, .decay = 2.0F}})),
        chained(listed(imaging_warp_map_kind_poles, std::array{imaging_warp_pole{.center = {0.25F, 0.3F}, .strength = 0.05F, .circulation = 0.03F, .exponent = 1.0F, .core = 0.1F}}))
    };
    @autoreleasepool {
        constexpr auto tiles = side / tile;
        const Operation_stage stage{side, side};
        std::ranges::for_each(std::views::enumerate(moments), [&](const auto& row) {
            const auto& [map, moment] = row;
            auto warp = chain_over(stage, moment);
            warp.regions = {.tile = tile, .cuts = tile};
            each_pixel(drawn(stage, warp, imaging_warp_role_regions, {.width = tiles, .height = tiles}), tiles, [&](std::uint32_t x, std::uint32_t y, const auto& read) {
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
    }
}

TEST_CASE("A part of the result that shows nothing reads nothing, whatever map follows", "[warp]") {
    const auto moment = chained(shifted(-20, 0, imaging_warp_edge_black), shifted(3));
    const auto reach = imaging_warp_reach(&clamped, moment.data(), moment.size(), packed_float2{64.0F, 64.0F}, {.low = {0.0F, 0.0F}, .high = {8.0F, 64.0F}});
    CHECK(reach.source.high.x < reach.source.low.x);
    CHECK((std::array{reach.farthest.x, reach.farthest.y} == std::array{0.0F, 0.0F}));
}

}
