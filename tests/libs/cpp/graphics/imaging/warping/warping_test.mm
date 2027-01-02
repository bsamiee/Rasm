#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <numbers>
#include <ranges>
#include <vector>

#import <Metal/MTLTexture.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/imaging/warping/maps.h"
#include "graphics/imaging/warping/resampling.h"
#include "graphics/imaging/warping/strokes.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/camera.h"
#include "graphics/shading/textures.h"
#include "metal/buffer.hxx"
#include "metal/image.hxx"
#include "metal/operation.hxx"
#include "testing/tolerance.hxx"

namespace imaging {

namespace {

using test::metal::Extent;
using test::metal::Operation_stage;

// --- [VALUES] --------------------------------------------------------------------------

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

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename... Maps>
auto chained(const Maps&... maps) -> std::vector<std::byte> {
    constexpr parameter_step moment{.stride = (sizeof(parameter_step) + ... + sizeof(Instruction<Maps>))};
    return graphics::scheduling::Record{moment, Instruction<Maps>{.parameters = maps}...}.bytes;
}

constexpr auto map_of(imaging_warp_map_kind kind, imaging_warp_edge edge = imaging_warp_edge_open) -> imaging_warp_map {
    return {.kind = kind, .share = 1.0F, .across = edge, .down = edge, .fields = 0U};
}

template <typename Row, std::size_t Count>
auto listed(imaging_warp_map_kind kind, const std::array<Row, Count>& rows) {
    struct List {
        struct alignas(sizeof(parameter_step)) {
            imaging_warp_rows rows;
        } header;

        std::array<Row, Count> items;
    };

    return List{.header = {.rows = {.map = map_of(kind), .count = Count}}, .items = rows};
}

constexpr auto homography(packed_float4x4 matrix, imaging_warp_edge edge = imaging_warp_edge_open) -> imaging_warp_homography {
    return {.map = map_of(imaging_warp_map_kind_homography, edge), .matrix = matrix};
}

constexpr auto shifted(float right, float down = 0.0F, imaging_warp_edge edge = imaging_warp_edge_open) -> imaging_warp_homography {
    return homography({.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {right, down, 0, 1}}}, edge);
}

// --- [FIXTURES] ------------------------------------------------------------------------

auto chain_over(const Operation_stage& stage, const std::vector<std::byte>& moment [[clang::lifetimebound]]) -> imaging_warp {
    auto sampling = clamped;
    sampling.region = {.right = static_cast<std::int32_t>(stage.size.width), .bottom = static_cast<std::int32_t>(stage.size.height)};
    return {.sampling = sampling, .moments = moment.data(), .bytes = moment.size()};
}

auto warped(const Operation_stage& stage, const std::vector<std::byte>& moment, id<MTLTexture> picture, const auto&... reached) -> std::vector<std::array<float, 4>> {
    const imaging_warp_frame frame{.picture = texture_table(picture)};
    constexpr auto content = imaging_warp_content_color;
    auto warp = chain_over(stage, moment);
    warp.frames = &frame;
    warp.frame_count = 1U;
    warp.contents = &content;
    warp.plane_count = 1U;
    return stage.picture(imaging_warp_plan, warp, imaging_warp_role_plane, {}, {}, {reached..., picture});
}

}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [RESAMPLING]

TEST_CASE("A warp refuses fields outside their own map or behind an incomplete sampling header", "[warp]") {
    constexpr scheduling_request request{.width = 1U, .height = 1U, .wanted = std::uint64_t{1} << imaging_warp_role_places};
    const auto planned = [&](std::uint32_t map_fields, std::uint32_t sampling_fields) {
        auto move = shifted(1.0F);
        move.map.fields = map_fields;
        const auto moment = chained(move);
        imaging_warp warp{.sampling = clamped, .moments = moment.data(), .bytes = moment.size()};
        warp.sampling.region = {.right = 1, .bottom = 1};
        warp.sampling.fields = sampling_fields;
        return imaging_warp_plan(&warp, &request, nullptr, 0UZ, nullptr);
    };
    REQUIRE(planned(0U, 0U) > 0UZ);
    CHECK(planned(sizeof(Instruction<imaging_warp_homography>), 0U) == 0UZ);
    CHECK(planned(0U, sizeof(imaging_warp_sampling) - sizeof(parameter_step)) == 0UZ);
    CHECK(planned(0U, sizeof(imaging_warp_sampling) + sizeof(parameter_step) + sizeof(Instruction<imaging_warp_homography>)) == 0UZ);
}

TEST_CASE("A picture one map pushes past its edge comes back whole, unless that map ends at its edge", "[native][gpu][warp]") {
    const auto edge = GENERATE(imaging_warp_edge_open, imaging_warp_edge_black);
    CAPTURE(edge);
    test::metal::with_stage(16U, 4U, [&](const Operation_stage& stage) {
        const auto ramp = [](std::uint32_t x, std::uint32_t y) static { return std::array{static_cast<float>(x) / 16.0F, static_cast<float>(y) / 4.0F, 0.5F, 1.0F}; };
        const auto shown = warped(stage, chained(shifted(6, 0, edge), shifted(-6)), stage.plane(ramp));
        stage.each_pixel(shown, [&](std::uint32_t x, std::uint32_t y, const auto& texel) {
            CAPTURE(x, y);
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(edge == imaging_warp_edge_black && x >= 10U ? std::array<float, 4>{} : ramp(x, y), test::Tolerance{.absolute = 1e-4}));
        });
    });
}

TEST_CASE("An exchanged map holds the place each pixel shows in shares from the lower left, as other programs read one", "[native][gpu][warp]") {
    constexpr std::uint32_t width = 24U;
    constexpr std::uint32_t height = 16U;
    test::metal::with_stage(width, height, [](const Operation_stage& stage) static {
        const auto moment = chained(shifted(3, 2));
        auto warp = chain_over(stage, moment);
        warp.placement.exchanged = 1U;
        stage.each_pixel(stage.picture(imaging_warp_plan, warp, imaging_warp_role_places), [](std::uint32_t x, std::uint32_t y, const auto& place) static {
            CAPTURE(x, y);
            const auto right = std::min(static_cast<float>(x) + 3.5F, float{width} - 0.5F) / float{width};
            const auto below = std::min(static_cast<float>(y) + 2.5F, float{height} - 0.5F) / float{height};
            CHECK_THAT(place, Catch::Matchers::RangeEquals(std::array{right, 1.0F - below, 0.0F, 1.0F}, test::Tolerance{.absolute = 1e-6}));
        });
    });
}

TEST_CASE("Moves read at nearest sampling take each pixel whole", "[native][gpu][warp]") {
    constexpr std::uint32_t width = 8U;
    test::metal::with_stage(width, 1U, [](const Operation_stage& stage) static {
        const auto color = [](std::uint32_t x) static { return std::array{static_cast<float>(x) / width, 1.0F - static_cast<float>(x * x) / 64.0F, 0.5F, 1.0F}; };
        const auto moves = stage.plane([](std::uint32_t x, std::uint32_t) static { return std::array{x % 2U == 0U ? 1.0F : -1.0F, 0.0F, 0.0F, 1.0F}; });
        const imaging_warp_picture swapped{
            .map = map_of(imaging_warp_map_kind_picture),
            .reading = imaging_warp_reading_offsets,
            .plane = texture_table(moves),
            .gain = {.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {0, 0, 0, 1}}},
            .sampling = shading_texture_filter_nearest
        };
        const auto shown = warped(stage, chained(swapped), stage.plane([&](std::uint32_t x, std::uint32_t) { return color(x); }), moves);
        stage.each_pixel(shown, [&](std::uint32_t x, std::uint32_t, const auto& texel) {
            CAPTURE(x);
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(color(x ^ 1U), test::Tolerance{.absolute = 1e-4}));
        });
    });
}

// --- [BOUNDS]

TEST_CASE("The bound of a tile holds what its pixels read through each kind of map, and little more", "[native][gpu][warp]") {
    constexpr std::uint32_t side = 64U;
    constexpr std::uint32_t tile = 32U;
    constexpr auto leaning = homography({.rows = {{0.8F, 0.1F, 0.02F, 0.001F}, {-0.1F, 0.7F, 0, 0}, {0, 0, 1, 0}, {3, 5, 0, 1}}});
    const std::array strokes{
        imaging_warp_stroke{.center = {0.4F, 0.5F}, .travel = {0.05F, 0.02F}, .radius = 0.2F, .falloff = 2.0F},
        imaging_warp_stroke{.center = {0.5F, 0.6F}, .radius = 0.2F, .turn = -0.5F, .falloff = 2.0F, .frozen = 0.8F},
        imaging_warp_stroke{.center = {0.6F, 0.4F}, .radius = 0.2F, .pressure = 0.4F, .turn = 0.5F, .falloff = 2.0F, .restored = 0.5F}
    };
    constexpr float quarter = std::numbers::pi_v<float> / 2.0F;
    const std::array moments{
        chained(leaning),
        chained(leaning, listed(imaging_warp_map_kind_strokes, strokes)),
        chained(imaging_warp_lens{
            .map = map_of(imaging_warp_map_kind_lens),
            .output = {.kind = shading_camera_projection_fisheye, .width = side, .height = side, .size = {quarter, quarter}, .sweep = quarter},
            .input = {.kind = shading_camera_projection_rectilinear, .width = side, .height = side, .size = {1.0F, 1.0F}, .sweep = quarter},
            .turn = {0.0F, std::sin(0.2F), 0.0F, std::cos(0.2F)}
        }),
        chained(imaging_warp_polar{.map = map_of(imaging_warp_map_kind_polar), .center = {0.4F, 0.6F}, .radius = 0.4F, .turn = 0.6F, .falloff = 1.0F, .zoom = 0.5F}),
        chained(imaging_warp_polar{.map = map_of(imaging_warp_map_kind_polar), .center = {0.4F, 0.9F}, .held = {0.0F, 1.0F}, .radius = 0.2F, .swell = 1.0F}),
        chained(imaging_warp_waves{
            .map = map_of(imaging_warp_map_kind_waves), .center = {0.3F, 0.4F}, .wavelength = {0.4F, 0.6F}, .amplitude = {0.5F, 1.0F}, .amount = {0.05F, 0.03F}, .decay = 1.0F, .count = 3U
        }),
        chained(imaging_warp_edges{.map = map_of(imaging_warp_map_kind_edges), .band = 0.3F, .curl = 0.1F, .pinch = 0.4F}),
        chained(listed(imaging_warp_map_kind_ripples, std::array{imaging_warp_ripple{.center = {0.3F, 0.4F}, .age = 1.0F, .amplitude = 0.1F, .frequency = 12.0F, .speed = 0.5F, .decay = 2.0F}})),
        chained(listed(imaging_warp_map_kind_poles, std::array{imaging_warp_pole{.center = {0.25F, 0.3F}, .strength = 0.05F, .circulation = 0.03F, .exponent = 1.0F, .core = 0.1F}}))
    };
    test::metal::with_stage(side, side, [&](const Operation_stage& stage) {
        constexpr auto tiles = side / tile;
        std::ranges::for_each(std::views::enumerate(moments), [&](const auto& row) {
            const auto& [map, moment] = row;
            auto warp = chain_over(stage, moment);
            warp.regions = {.tile = tile, .cuts = tile};
            Operation_stage::each_pixel(
                stage.picture(imaging_warp_plan, warp, imaging_warp_role_regions, {}, Extent{.width = tiles, .height = tiles}), tiles, [&](std::uint32_t x, std::uint32_t y, const auto& read) {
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
    const auto moment = chained(shifted(-20, 0, imaging_warp_edge_black), shifted(3));
    const auto reach = imaging_warp_reach(&clamped, moment.data(), moment.size(), packed_float2{64.0F, 64.0F}, {.low = {0.0F, 0.0F}, .high = {8.0F, 64.0F}});
    CHECK(reach.source.high.x < reach.source.low.x);
    CHECK((std::array{reach.farthest.x, reach.farthest.y} == std::array{0.0F, 0.0F}));
}

}
