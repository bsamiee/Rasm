#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <numbers>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "metal/image.hpp"
#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/warping/poses.h"
#include "graphics/imaging/warping/resampling.h"
#include "graphics/imaging/warping/strokes.h"
}

namespace imaging {

// --- [TYPES] ---------------------------------------------------------------------------

struct Moved_plane {
    id<MTLTexture> picture;
    Warp_content content{warp_content_color};
    float absent{};
    motion_field field{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RECORDS]

constexpr auto padded = [](std::vector<std::byte> bytes) static {
    bytes.resize((bytes.size() + 15U) / 16U * 16U);
    return bytes;
};

constexpr auto joined = [](std::vector<std::byte> held, const std::vector<std::byte>& next) static {
    held.append_range(next);
    return held;
};

constexpr auto bytes_of = [](const auto& record) static { return padded(std::as_bytes(std::span{&record, 1U}) | std::ranges::to<std::vector>()); };

constexpr auto stepped = [](const std::vector<std::byte>& content) static {
    return joined(bytes_of(metal_step_header{.stride = static_cast<std::uint32_t>(sizeof(metal_step_header) + content.size()), .reserved = {}}), content);
};

constexpr auto chained = [](const std::vector<std::vector<std::byte>>& maps) static {
    return stepped(std::ranges::fold_left(maps, std::vector<std::byte>{}, [](const std::vector<std::byte>& held, const std::vector<std::byte>& map) static { return joined(held, stepped(map)); }));
};

constexpr auto map_of = [](Warp_map_code kind) static { return Warp_map{.kind = kind, .share = 1.0F, .across = warp_edge_open, .down = warp_edge_open, .fields = 0U}; };

constexpr auto homography = [](std::array<packed_float4, 4> rows, Warp_edge edge = warp_edge_open) static {
    auto map = map_of(warp_map_code_homography);
    map.across = edge;
    map.down = edge;
    return bytes_of(Warp_homography{.map = map, .matrix = {.rows = {rows[0], rows[1], rows[2], rows[3]}}});
};

constexpr auto shifted = [](float right, float down = 0.0F, Warp_edge edge = warp_edge_open) static { return homography({{{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {right, down, 0, 1}}}, edge); };

constexpr auto sampled = [](metal_wrap_mode_code wrap, std::uint32_t moments = 1U) static {
    return Warp_sampling{
        .softened = {},
        .sampling = metal_sampling_code_linear,
        .reach = 1,
        .across = wrap,
        .down = wrap,
        .share = 1.0F,
        .axis = {0.5F, 0.5F},
        .sides = warp_sides_both,
        .taps = 256U,
        .shutter = {},
        .moments = moments,
        .frames = 1U,
        .interval = 1.0F
    };
};

constexpr auto lens = [](shading_camera_projection kind, float width, float height) static {
    constexpr float quarter = std::numbers::pi_v<float> / 2.0F;
    const float span = kind == shading_camera_projection_fisheye ? quarter : 1.0F;
    return shading_camera_lens{.kind = kind, .width = static_cast<std::uint32_t>(width), .height = static_cast<std::uint32_t>(height), .size = {span, span * height / width}, .sweep = quarter};
};

constexpr auto seen_through = [](const shading_camera_lens& output, const shading_camera_lens& input, float heading) static {
    return bytes_of(Warp_lens{.map = map_of(warp_map_code_lens), .output = output, .input = input, .turn = {0.0F, std::sin(0.5F * heading), 0.0F, std::cos(0.5F * heading)}});
};

// --- [PASSES]

constexpr auto warped =
    [](const Image& image, const std::vector<Moved_plane>& planes, const Warp_sampling& sampling, const std::vector<std::vector<std::byte>>& moments, std::vector<id<MTLAllocation>> read = {}) static {
        const auto blank = [&](const auto&) {
            const std::vector<std::array<float, 4>> texels(image.extent.width * image.extent.height);
            return checked(image.gpu.texture(image.extent, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderWrite, std::as_bytes(std::span{texels})));
        };
        const auto outputs = planes | std::views::transform(blank) | std::ranges::to<std::vector>();
        const auto frames = planes | std::views::transform([](const Moved_plane& plane) static {
            return Warp_frame{.picture = std::bit_cast<metal_table_texture>(plane.picture.gpuResourceID), .motion = {}, .field = plane.field, .absent = plane.absent, .reserved = 0U};
        }) | std::ranges::to<std::vector>();
        const auto contents = std::ranges::fold_right(planes, 0U, [](const Moved_plane& plane, std::uint32_t held) static { return (held << 4U) | plane.content; });
        const auto record = std::ranges::fold_left(moments, bytes_of(sampling), joined);
        const auto bound = [](const auto& row) static {
            const auto [index, texture] = row;
            return test::metal::Texture_binding{.index = static_cast<NSUInteger>(index), .texture = texture};
        };
        read.append_range(planes | std::views::transform([](const Moved_plane& plane) static -> id<MTLAllocation> { return plane.picture; }));
        const std::vector<Step> steps{test::metal::Dispatch{
            .entry = "imaging_warp",
            .grid = image.extent,
            .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(record))}, {.index = 1, .buffer = checked(image.gpu.upload(frames))}},
            .textures = outputs | std::views::enumerate | std::views::transform(bound) | std::ranges::to<std::vector>(),
            .indirect_resources = std::move(read),
            .constants = {{.index = warp_constant_contents, .value = contents}, {.index = warp_constant_followed, .value = false}}
        }};
        static_cast<void>(checked(image.gpu.run(steps)));
        return outputs | std::views::transform([&](id<MTLTexture> output) { return checked(image.gpu.read_texture<std::array<float, 4>>(output)); }) | std::ranges::to<std::vector>();
    };

constexpr auto placed = [](const Image& image, const Warp_sampling& sampling, const std::vector<std::byte>& moment, bool exchanged) static {
    const Warp_placement placement{.width = 0U, .height = 0U, .moment = 0U, .exchanged = exchanged ? 1U : 0U, .parting = 0.0F};
    return image.pass(
        {.entry = "imaging_warp_places",
            .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(joined(bytes_of(sampling), moment)))}, {.index = 1, .buffer = image.uniform(placement)}},
            .constants = {{.index = warp_constant_followed, .value = false}}});
};

constexpr auto brushed = [](const Image& image, std::span<const Warp_stroke> strokes) static {
    const auto side = static_cast<std::uint32_t>(image.extent.width);
    const Warp_brushing brushing{.work = {.width = side, .height = side, .count = static_cast<std::uint32_t>(strokes.size()), .kept = 1.0F}, .strokes = strokes.data()};
    return test::metal::Operation_stage{side, side}.picture(imaging_warp_strokes_plan, brushing, warp_strokes_role_offsets, {});
};

constexpr auto scribble = [](std::size_t count) static {
    return std::views::indices(count) | std::views::transform([](std::size_t index) static {
        const auto turn = 2.3999632F * static_cast<float>(index);
        const auto away = 0.42F * std::sqrt((static_cast<float>(index) + 0.5F) / 60.0F);
        return Warp_stroke{
            .center = {0.5F + (away * std::cos(turn)), 0.5F + (away * std::sin(turn))},
            .travel = {0.05F * std::sin(turn), 0.05F * std::cos(turn)},
            .radius = 0.12F,
            .pressure = index % 3U == 0U ? 0.4F : 0.0F,
            .turn = index % 3U == 1U ? 0.5F : 0.0F,
            .falloff = 2.0F,
            .restored = index % 7U == 0U ? 0.5F : 0.0F,
            .frozen = index % 11U == 5U ? 0.8F : 0.0F
        };
    }) | std::ranges::to<std::vector>();
};

// --- [TESTS] ---------------------------------------------------------------------------

// --- [CHAINS]

TEST_CASE("A picture one map pushes past its edge comes back whole, unless that map ends at its edge", "[gpu][warp]") {
    const auto edge = GENERATE(warp_edge_open, warp_edge_black);
    CAPTURE(edge);
    with_image(16, 4, [edge](const Image& image) {
        const auto ramp = [](NSUInteger x, NSUInteger y) static { return std::array{static_cast<float>(x) / 16.0F, static_cast<float>(y) / 4.0F, 0.5F, 1.0F}; };
        const auto shown = warped(image, {{.picture = image.plane(16, 4, ramp)}}, sampled(metal_wrap_mode_code_clamp), {chained({shifted(6, 0, edge), shifted(-6)})});
        image.each_pixel(shown.front(), [&](NSUInteger x, NSUInteger y, const auto& texel) {
            CAPTURE(x, y);
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(edge == warp_edge_black && x >= 10U ? std::array{0.0F, 0.0F, 0.0F, 0.0F} : ramp(x, y), test::Tolerance{.absolute = 1e-4}));
        });
    });
}

TEST_CASE("An open shutter leaves one even trail between two moments", "[gpu][warp]") {
    constexpr NSUInteger width = 64;
    constexpr NSUInteger lamp = 40;
    constexpr float way = 16.0F;
    with_image(width, 2, [](const Image& image) static {
        const auto source = image.plane(width, 2, [](NSUInteger x, NSUInteger) static { return std::array{x == lamp ? 1.0F : 0.0F, 0.0F, 0.0F, 1.0F}; });
        auto sampling = sampled(metal_wrap_mode_code_clamp, 2U);
        sampling.shutter.seconds = 0.5F;
        const auto shown = warped(image, {{.picture = source}}, sampling, {chained({shifted(0)}), chained({shifted(way)})}).front();
        CHECK_THAT(std::ranges::fold_left(shown | std::views::take(width) | std::views::transform([](const auto& texel) static { return texel[0]; }), 0.0F, std::plus{}),
            Catch::Matchers::WithinAbs(1.0, 0.02));
        std::ranges::for_each(shown | std::views::take(lamp - 1U) | std::views::drop(lamp - 14U), [](const auto& texel) static { CHECK_THAT(texel[0], Catch::Matchers::WithinRel(1.0F / way, 0.2F)); });
    });
}

TEST_CASE("Rows read in turn each see their own moment", "[gpu][warp]") {
    constexpr NSUInteger side = 32;
    with_image(side, side, [](const Image& image) static {
        const auto source = image.plane(side, side, [](NSUInteger x, NSUInteger) static { return std::array{static_cast<float>(x), 0.0F, 0.0F, 1.0F}; });
        auto sampling = sampled(metal_wrap_mode_code_clamp, 2U);
        sampling.shutter.readout = packed_float2{0.0F, 0.02F};
        const auto shown = warped(image, {{.picture = source, .content = warp_content_averaged}}, sampling, {chained({shifted(0)}), chained({shifted(8)})}).front();
        std::ranges::for_each(std::views::indices(side), [&](NSUInteger y) {
            CAPTURE(y);
            CHECK_THAT(shown[(y * side) + 10U][0], Catch::Matchers::WithinAbs(10.0 + (8.0 * (static_cast<double>(y) + 0.5) / static_cast<double>(side)), 0.05));
        });
    });
}

TEST_CASE("An exchanged map reads back to the same picture", "[gpu][warp]") {
    constexpr NSUInteger side = 24;
    with_image(side, side, [](const Image& image) static {
        const auto source = image.plane(side, side, [](NSUInteger x, NSUInteger y) static { return std::array{static_cast<float>(x) / side, static_cast<float>(y) / side, 0.25F, 1.0F}; });
        const auto chain = chained(
            {homography({{{0.9F, 0.1F, 0, 0.002F}, {-0.08F, 0.95F, 0, 0}, {0, 0, 1, 0}, {1.5F, 0.5F, 0, 1}}}),
                bytes_of(Warp_polar{.map = map_of(warp_map_code_polar), .center = {0.4F, 0.6F}, .radius = 0.4F, .turn = 0.6F, .falloff = 1.0F})});
        const auto sampling = sampled(metal_wrap_mode_code_clamp);
        const auto map = image.plane(placed(image, sampling, chain, true), side);
        const Warp_picture reading{
            .map = map_of(warp_map_code_picture),
            .reading = warp_reading_places,
            .plane = std::bit_cast<metal_table_texture>(map.gpuResourceID),
            .gain = warp_gain_exchanged,
            .farthest = {},
            .sampling = metal_sampling_code_linear,
            .reach = 1,
            .carried = 0.0F,
            .reserved = 0U
        };
        const auto direct = warped(image, {{.picture = source}}, sampling, {chain}).front();
        const auto exchanged = warped(image, {{.picture = source}}, sampling, {chained({bytes_of(reading)})}, {map}).front();
        image.each_pixel(exchanged, [&](NSUInteger x, NSUInteger y, const auto& texel) {
            CAPTURE(x, y);
            const auto inside = std::min(x, y) > 0U && std::max(x, y) + 1U < side;
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(direct[(y * side) + x], test::Tolerance{.absolute = inside ? 5e-3 : 5e-2}));
        });
    });
}

// --- [PLANES]

TEST_CASE("Depth, normals and identities follow a picture through a lens and a turn of the camera", "[gpu][warp]") {
    constexpr NSUInteger side = 32;
    constexpr float distance = 2.0F;
    const auto heading = GENERATE(0.0F, 0.4F);
    CAPTURE(heading);
    with_image(side, side, [heading](const Image& image) {
        const auto wall = lens(shading_camera_projection_rectilinear, side, side);
        const auto shown = warped(image,
            {{.picture = image.solid({distance, 0, 0, 1}, side, side), .content = warp_content_depth, .absent = -1.0F},
                {.picture = image.solid({0, 0, 1, 1}, side, side), .content = warp_content_normal},
                {.picture = image.solid({7, 0, 0, 1}, side, side), .content = warp_content_exact, .absent = -3.0F}},
            sampled(metal_wrap_mode_code_black),
            {chained({seen_through(lens(shading_camera_projection_fisheye, side, side), wall, heading)})});
        const auto middle = (side / 2U * side) + (side / 2U);
        CHECK_THAT(shown[0][middle][0], Catch::Matchers::WithinRel(distance / std::cos(heading), 0.02F));
        CHECK_THAT((std::array{shown[1][middle][0], shown[1][middle][1], shown[1][middle][2]}),
            Catch::Matchers::RangeEquals(std::array{-std::sin(heading), 0.0F, std::cos(heading)}, test::Tolerance{.absolute = 1e-3}));
        CHECK_THAT(shown[2][middle][0], Catch::Matchers::WithinULP(7.0F, 0));
        CHECK_THAT(shown[2].front()[0], Catch::Matchers::WithinULP(-3.0F, 0));
    });
}

TEST_CASE("Normals turn and flip with the picture that holds them", "[gpu][warp]") {
    const auto flipped = GENERATE(false, true);
    CAPTURE(flipped);
    with_image(8, 8, [flipped](const Image& image) {
        const auto quarter = homography({{{0, 1, 0, 0}, {-1, 0, 0, 0}, {0, 0, 1, 0}, {8, 0, 0, 1}}});
        const auto mirror = homography({{{-1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {8, 0, 0, 1}}});
        const auto expected = flipped ? std::array{-0.6F, 0.0F, 0.8F} : std::array{0.0F, 0.6F, 0.8F};
        const auto turned =
            warped(image, {{.picture = image.solid({0.6F, 0.0F, 0.8F, 1.0F}, 8, 8), .content = warp_content_normal}}, sampled(metal_wrap_mode_code_clamp), {chained({flipped ? mirror : quarter})})
                .front();
        image.each_pixel(turned, [&](NSUInteger x, NSUInteger y, const auto& texel) {
            CAPTURE(x, y);
            CHECK_THAT((std::array{texel[0], texel[1], texel[2]}), Catch::Matchers::RangeEquals(expected, test::Tolerance{.absolute = 1e-4}));
        });
    });
}

TEST_CASE("A still picture under a moving map moves the other way", "[gpu][warp]") {
    with_image(8, 8, [](const Image& image) static {
        auto sampling = sampled(metal_wrap_mode_code_clamp, 2U);
        sampling.interval = 0.5F;
        const motion_field field{.across = {1, 0}, .down = {0, 1}, .span = 0.25F, .moment = 0.0F, .confident = 0U, .fit = picture_fit_stretched};
        const auto moved =
            warped(image, {{.picture = image.solid({0, 0, 0, 1}, 8, 8), .content = warp_content_motion, .field = field}}, sampling, {chained({shifted(0)}), chained({shifted(4, -2)})}).front();
        CHECK_THAT((std::array{moved[36][0], moved[36][1]}), Catch::Matchers::RangeEquals(std::array{-2.0F, 1.0F}, test::Tolerance{.absolute = 1e-3}));
    });
}

// --- [STROKES]

TEST_CASE("A long push drags the picture along without folding it", "[gpu][warp]") {
    constexpr NSUInteger side = 64;
    with_image(side, side, [](const Image& image) static {
        const std::array push{Warp_stroke{.center = {0.5F, 0.5F}, .travel = {0.5F, 0.0F}, .radius = 0.15F, .falloff = 2.0F}};
        const auto ways = brushed(image, push);
        const auto place = [&](NSUInteger x) { return (static_cast<float>(x) + 0.5F) / side + ways[(side / 2U * side) + x][0]; };
        CHECK(std::ranges::all_of(std::views::indices(side - 1U), [&](NSUInteger x) { return place(x + 1U) > place(x); }));
        CHECK(place(46) < 0.35F);
    });
}

TEST_CASE("A stroke that freezes holds against the strokes after it alone", "[gpu][warp]") {
    constexpr NSUInteger side = 9;
    with_image(side, side, [](const Image& image) static {
        const Warp_stroke before{.center = {0.5F, 0.5F}, .travel = {0.0F, 0.02F}, .radius = 0.4F, .falloff = 2.0F};
        const Warp_stroke freeze{.center = {0.5F, 0.5F}, .radius = 0.2F, .frozen = 1.0F};
        const Warp_stroke after{.center = {0.5F, 0.5F}, .travel = {0.02F, 0.0F}, .radius = 0.4F, .falloff = 2.0F};
        const auto center = [](const auto& ways) static { return std::array{ways[40][0], ways[40][1]}; };
        CHECK_THAT(center(brushed(image, std::array{before, freeze, after})), Catch::Matchers::RangeEquals(std::array{0.0F, -0.02F}, test::Tolerance{.absolute = 1e-3}));
        CHECK_THAT(center(brushed(image, std::array{before, after})), Catch::Matchers::RangeEquals(std::array{-0.02F, -0.02F}, test::Tolerance{.absolute = 1e-3}));
    });
}

TEST_CASE("Strokes laid into a plane move each place as strokes in a chain do", "[gpu][warp]") {
    constexpr NSUInteger side = 48;
    with_image(side, side, [](const Image& image) static {
        const auto moving = scribble(60) | std::views::filter([](const Warp_stroke& stroke) static { return stroke.frozen == 0.0F; }) | std::ranges::to<std::vector>();
        const Warp_rows rows{.map = map_of(warp_map_code_strokes), .count = static_cast<std::uint32_t>(moving.size())};
        const auto listed = joined(bytes_of(rows), padded(std::as_bytes(std::span{moving}) | std::ranges::to<std::vector>()));
        const auto places = placed(image, sampled(metal_wrap_mode_code_clamp), chained({listed}), false);
        image.each_pixel(brushed(image, moving), [&](NSUInteger x, NSUInteger y, const auto& way) {
            CAPTURE(x, y);
            const auto& place = places[(y * side) + x];
            const std::array expected{place[0] - ((static_cast<float>(x) + 0.5F) / side), place[1] - ((static_cast<float>(y) + 0.5F) / side)};
            CHECK_THAT((std::array{way[0], way[1]}), Catch::Matchers::RangeEquals(expected, test::Tolerance{.absolute = 2e-6}));
        });
    });
}

TEST_CASE("Freezing ends a run of strokes, and a run holds as many as follow one another", "[warp]") {
    const Warp_stroke push{.travel = {0.1F, 0.0F}, .radius = 0.1F};
    const Warp_stroke freeze{.radius = 0.1F, .frozen = 1.0F};
    const auto passes = [](std::span<const Warp_stroke> strokes) static {
        const Warp_brushing brushing{.work = {.width = 64U, .height = 64U, .count = static_cast<std::uint32_t>(strokes.size()), .kept = 1.0F}, .strokes = strokes.data()};
        const scheduling_request request{.width = 32U, .height = 32U};
        std::vector<std::byte> storage(imaging_warp_strokes_plan(&brushing, &request, nullptr, 0U, nullptr));
        REQUIRE(!storage.empty());
        REQUIRE(imaging_warp_strokes_plan(&brushing, &request, storage.data(), storage.size(), nullptr) == storage.size());
        return static_cast<const scheduling_plan*>(__builtin_assume_aligned(storage.data(), alignof(scheduling_plan)))->pass_count;
    };
    CHECK(passes({}) == 1U);
    CHECK(passes(std::array{push, push, push}) == 1U);
    CHECK(passes(std::array{push, push, freeze, freeze}) == 1U);
    CHECK(passes(std::array{push, freeze, freeze, push, push}) == 3U);
}

// --- [BOUNDS]

TEST_CASE("The bound of a tile holds what its pixels read, and little more", "[gpu][warp]") {
    constexpr NSUInteger side = 64;
    constexpr std::uint32_t tile = 32;
    const auto count = GENERATE(0UZ, 12UZ);
    CAPTURE(count);
    with_image(2, 2, [count](const Image& image) {
        const auto strokes = scribble(count);
        const Warp_rows rows{.map = map_of(warp_map_code_strokes), .count = static_cast<std::uint32_t>(strokes.size())};
        const auto moment = chained(
            {homography({{{0.8F, 0.1F, 0.02F, 0.001F}, {-0.1F, 0.7F, 0, 0}, {0, 0, 1, 0}, {3, 5, 0, 1}}}),
                joined(bytes_of(rows), padded(std::as_bytes(std::span{strokes}) | std::ranges::to<std::vector>()))});
        const auto sampling = sampled(metal_wrap_mode_code_clamp);
        const Warp_regions regions{.width = side, .height = side, .source_width = side, .source_height = side, .tile = tile, .cuts = tile};
        const auto measured = image.pass(
            {.entry = "imaging_warp_regions",
                .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(joined(bytes_of(sampling), moment)))}, {.index = 1, .buffer = image.uniform(regions)}},
                .constants = {{.index = warp_constant_followed, .value = false}}});
        image.each_pixel(measured, [&](NSUInteger x, NSUInteger y, const auto& bounds) {
            CAPTURE(x, y);
            const auto low = std::array{static_cast<float>(x * tile), static_cast<float>(y * tile)};
            const auto reach = imaging_warp_reach(
                &sampling, moment.data(), moment.size(), packed_float2{static_cast<float>(side), static_cast<float>(side)}, {.low = {low[0], low[1]}, .high = {low[0] + tile, low[1] + tile}});
            const auto within = [&](float edge) { return std::clamp(edge, 0.0F, static_cast<float>(side)); };
            CHECK(reach.source.low.x <= within(bounds[0]) + 1e-3F);
            CHECK(reach.source.low.y <= within(bounds[1]) + 1e-3F);
            CHECK(reach.source.high.x >= within(bounds[2]) - 1e-3F);
            CHECK(reach.source.high.y >= within(bounds[3]) - 1e-3F);
            CHECK((count > 0U || reach.source.high.x - reach.source.low.x <= within(bounds[2]) - within(bounds[0]) + 3.0F));
        });
    });
}

TEST_CASE("A chain reaches as far as its maps move, and no farther where they move nothing", "[warp]") {
    const auto sampling = sampled(metal_wrap_mode_code_clamp);
    const auto reached = [&](const std::vector<std::byte>& map) {
        const auto moment = chained({map});
        return imaging_warp_reach(&sampling, moment.data(), moment.size(), packed_float2{400, 200}, {.low = {0, 0}, .high = {400, 200}}).farthest;
    };
    CHECK_THAT(reached(shifted(12, -7)).x, Catch::Matchers::WithinAbs(13.0, 1e-3));
    CHECK_THAT(reached(shifted(12, -7)).y, Catch::Matchers::WithinAbs(8.0, 1e-3));
    CHECK_THAT(reached(bytes_of(Warp_turbulence{.map = map_of(warp_map_code_turbulence), .amount = {0.02F, 0.01F}})).x, Catch::Matchers::WithinAbs(5.0, 1e-3));
    CHECK_THAT(reached(bytes_of(Warp_picture{.map = map_of(warp_map_code_picture), .reading = warp_reading_offsets, .farthest = {0.05F, 0.0F}})).x, Catch::Matchers::WithinAbs(11.0, 1e-3));
    CHECK_THAT(reached(bytes_of(Warp_picture{.map = map_of(warp_map_code_picture), .reading = warp_reading_offsets})).x, Catch::Matchers::WithinAbs(400.0, 1e-3));
}

// --- [POSES]

TEST_CASE("Four corners reach four others from either side, and folded ones are refused", "[warp]") {
    const Warp_corners facade{.places = {{12, 30}, {220, 8}, {240, 190}, {4, 170}}};
    const auto upright = GENERATE(Warp_corners{.places = {{0, 0}, {256, 0}, {256, 192}, {0, 192}}}, Warp_corners{.places = {{256, 0}, {0, 0}, {0, 192}, {256, 192}}});
    const auto pinned = warp_pinned(facade, upright);
    REQUIRE(pinned.fits == 1U);
    std::ranges::for_each(std::views::zip(facade.places, upright.places), [&](const auto& pair) {
        const auto& [from, to] = pair;
        const auto along = [&](float x, float y, float w) { return (from.x * x) + (from.y * y) + w; };
        const float depth = along(pinned.matrix.rows[0].w, pinned.matrix.rows[1].w, pinned.matrix.rows[3].w);
        CHECK(depth > 0.0F);
        CHECK_THAT(along(pinned.matrix.rows[0].x, pinned.matrix.rows[1].x, pinned.matrix.rows[3].x) / depth, Catch::Matchers::WithinAbs(to.x, 1e-2));
        CHECK_THAT(along(pinned.matrix.rows[0].y, pinned.matrix.rows[1].y, pinned.matrix.rows[3].y) / depth, Catch::Matchers::WithinAbs(to.y, 1e-2));
    });
    const Warp_corners crossed{.places = {{0, 0}, {256, 192}, {256, 0}, {0, 192}}};
    CHECK(warp_pinned(facade, crossed).fits == 0U);
}

}
