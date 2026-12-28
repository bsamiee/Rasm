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
#include <numbers>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "graphics/scheduling/plan.hpp"
#include "metal/image.hpp"
#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/warping/poses.h"
#include "graphics/imaging/warping/resampling.h"
#include "graphics/imaging/warping/strokes.h"
}

namespace imaging {
namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Moved_plane {
    id<MTLTexture> picture;
    warp_content content{warp_content_color};
    float absent{};
    motion_field field{};
};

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

constexpr auto sampled(metal_wrap_mode_code wrap, std::uint32_t moments = 1U) -> Warp_sampling {
    return {.sampling = metal_sampling_code_linear, .reach = 1, .across = wrap, .down = wrap, .share = 1.0F, .axis = {0.5F, 0.5F}, .taps = 256U, .moments = moments, .frames = 1U, .interval = 0.5F};
}

// --- [PASSES]

auto warped(const Image& image, const std::vector<Moved_plane>& planes, const Warp_sampling& sampling, const auto&... moments) -> std::vector<std::vector<std::array<float, 4>>> {
    const auto outputs = planes
                         | std::views::transform([&](const Moved_plane&) { return checked(image.gpu.texture(image.extent, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderWrite)); })
                         | std::ranges::to<std::vector>();
    const auto frames = planes | std::views::transform([](const Moved_plane& plane) static {
        return Warp_frame{.picture = std::bit_cast<metal_table_texture>(plane.picture.gpuResourceID), .motion = {}, .field = plane.field, .absent = plane.absent, .reserved = 0U};
    }) | std::ranges::to<std::vector>();
    const auto contents = std::ranges::fold_right(planes, 0U, [](const Moved_plane& plane, std::uint32_t held) static { return (held << 4U) | plane.content; });
    const auto bound = [](NSUInteger index, id<MTLTexture> output) static { return test::metal::Texture_binding{.index = index, .texture = output}; };
    const std::vector<Step> steps{test::metal::Dispatch{
        .entry = "imaging_warp",
        .grid = image.extent,
        .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(padded(padded(sampling), moments...)))}, {.index = 1, .buffer = checked(image.gpu.upload(frames))}},
        .textures = std::views::zip_transform(bound, std::views::indices(outputs.size()), outputs) | std::ranges::to<std::vector>(),
        .indirect_resources = planes | std::views::transform([](const Moved_plane& plane) static -> id<MTLAllocation> { return plane.picture; }) | std::ranges::to<std::vector>(),
        .constants = {{.index = warp_constant_contents, .value = contents}, {.index = warp_constant_followed, .value = false}}
    }};
    static_cast<void>(checked(image.gpu.run(steps)));
    return outputs | std::views::transform([&](id<MTLTexture> output) { return checked(image.gpu.read_texture<std::array<float, 4>>(output)); }) | std::ranges::to<std::vector>();
}

auto traced(const Image& image, std::string entry, const auto& settings, const std::vector<std::byte>& moment, std::vector<test::metal::Texture_binding> optional = {})
    -> std::vector<std::array<float, 4>> {
    return image.pass(
        {.entry = std::move(entry),
            .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(padded(padded(sampled(metal_wrap_mode_code_clamp)), moment)))}, {.index = 1, .buffer = image.uniform(settings)}},
            .textures = std::move(optional),
            .constants = {{.index = warp_constant_followed, .value = false}}});
}

auto brushed(std::uint32_t side, std::span<const Warp_stroke> strokes) -> std::vector<std::array<float, 4>> {
    const Warp_brushing brushing{.work = {.width = side, .height = side, .count = static_cast<std::uint32_t>(strokes.size()), .kept = 1.0F}, .strokes = strokes.data()};
    return test::metal::Operation_stage{side, side}.picture(imaging_warp_strokes_plan, brushing, warp_strokes_role_offsets);
}

}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [CHAINS]

TEST_CASE("A picture one map pushes past its edge comes back whole, unless that map ends at its edge", "[gpu][warp]") {
    const auto edge = GENERATE(warp_edge_open, warp_edge_black);
    CAPTURE(edge);
    with_image(16, 4, [edge](const Image& image) {
        const auto ramp = [](NSUInteger x, NSUInteger y) static { return std::array{static_cast<float>(x) / 16.0F, static_cast<float>(y) / 4.0F, 0.5F, 1.0F}; };
        const auto shown = warped(image, {{.picture = image.plane(16, 4, ramp)}}, sampled(metal_wrap_mode_code_clamp), chained(shifted(6, 0, edge), shifted(-6)));
        image.each_pixel(shown.front(), [&](NSUInteger x, NSUInteger y, const auto& texel) {
            CAPTURE(x, y);
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(edge == warp_edge_black && x >= 10U ? std::array<float, 4>{} : ramp(x, y), test::Tolerance{.absolute = 1e-4}));
        });
    });
}

TEST_CASE("Rows read in turn each spread a lamp evenly over their own part of its way and keep all of its light", "[gpu][warp]") {
    constexpr NSUInteger width = 64;
    constexpr NSUInteger rows = 8;
    with_image(width, rows, [](const Image& image) static {
        const auto lamp = image.plane(width, rows, [](NSUInteger x, NSUInteger) static { return std::array{x == 40U ? 1.0F : 0.0F, 0.0F, 0.0F, 1.0F}; });
        auto sampling = sampled(metal_wrap_mode_code_clamp, 2U);
        sampling.shutter.seconds = 0.5F;
        sampling.shutter.readout = packed_float2{0.0F, 0.5F};
        const auto shown = warped(image, {{.picture = lamp}}, sampling, chained(shifted(0)), chained(shifted(16))).front();
        std::ranges::for_each(std::views::indices(rows), [&](NSUInteger row) {
            CAPTURE(row);
            const auto trail = Light_moments::of(std::span{shown}.subspan(row * width, width), width);
            CHECK_THAT(trail.light, Catch::Matchers::WithinAbs(1.0, 1e-3));
            CHECK_THAT(trail.across, Catch::Matchers::WithinAbs(35.5 - static_cast<double>(row), 0.05));
            CHECK_THAT(trail.wide, Catch::Matchers::WithinAbs(8.0 * 8.0 / 12.0, 0.25));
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
        const auto shown =
            warped(image, {{.picture = image.plane(width, 1, [&](NSUInteger x, NSUInteger) { return color(x); })}, {.picture = moves}}, sampled(metal_wrap_mode_code_clamp), chained(swapped));
        image.each_pixel(shown.front(), [&](NSUInteger x, NSUInteger, const auto& texel) {
            CAPTURE(x);
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(color(x ^ 1U), test::Tolerance{.absolute = 1e-4}));
        });
    });
}

// --- [PLANES]

TEST_CASE("Depth, normals and identities follow a picture through a lens and a turn of the camera", "[gpu][warp]") {
    constexpr std::uint32_t side = 32;
    constexpr float distance = 2.0F;
    const auto heading = GENERATE(0.0F, 0.4F);
    CAPTURE(heading);
    with_image(side, side, [heading](const Image& image) {
        const auto shown = warped(image,
            {{.picture = image.solid({distance, 0, 0, 1}, side, side), .content = warp_content_depth, .absent = -1.0F},
                {.picture = image.solid({0, 0, 1, 1}, side, side), .content = warp_content_normal},
                {.picture = image.solid({7, 0, 0, 1}, side, side), .content = warp_content_exact, .absent = -3.0F}},
            sampled(metal_wrap_mode_code_black),
            chained(through_a_fisheye(side, heading)));
        constexpr auto middle = (side / 2U * side) + (side / 2U);
        CHECK_THAT(shown[0][middle][0], Catch::Matchers::WithinRel(distance / std::cos(heading), 0.02F));
        CHECK_THAT(std::span{shown[1][middle]}.first<3>(), Catch::Matchers::RangeEquals(std::array{-std::sin(heading), 0.0F, std::cos(heading)}, test::Tolerance{.absolute = 1e-3}));
        CHECK_THAT(shown[2][middle][0], Catch::Matchers::WithinULP(7.0F, 0));
        CHECK_THAT(shown[2].front()[0], Catch::Matchers::WithinULP(-3.0F, 0));
    });
}

TEST_CASE("Normals and motion turn and flip with the picture that holds them, less the motion of the maps", "[gpu][warp]") {
    const auto flipped = GENERATE(false, true);
    CAPTURE(flipped);
    with_image(8, 8, [flipped](const Image& image) {
        const auto turn = flipped ? homography({{{-1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {8, 0, 0, 1}}}) : homography({{{0, 1, 0, 0}, {-1, 0, 0, 0}, {0, 0, 1, 0}, {8, 0, 0, 1}}});
        const motion_field field{.across = {1, 0}, .down = {0, 1}, .span = 0.25F, .moment = 0.0F, .confident = 0U, .fit = picture_fit_stretched};
        const auto shown = warped(image,
            {{.picture = image.solid({0.6F, 0.0F, 0.8F, 1.0F}, 8, 8), .content = warp_content_normal}, {.picture = image.solid({1, 3, 0, 1}, 8, 8), .content = warp_content_motion, .field = field}},
            sampled(metal_wrap_mode_code_clamp, 2U),
            chained(turn),
            chained(turn, shifted(4, -2)));
        const auto normal = flipped ? std::array{-0.6F, 0.0F, 0.8F} : std::array{0.0F, 0.6F, 0.8F};
        const auto motion = flipped ? std::array{1.0F, 4.0F} : std::array{4.0F, 1.0F};
        CHECK_THAT(std::span{shown[0][36]}.first<3>(), Catch::Matchers::RangeEquals(normal, test::Tolerance{.absolute = 1e-3}));
        CHECK_THAT(std::span{shown[1][36]}.first<2>(), Catch::Matchers::RangeEquals(motion, test::Tolerance{.absolute = 1e-3}));
    });
}

// --- [STROKES]

TEST_CASE("A long push drags the picture along without folding it", "[gpu][warp]") {
    constexpr std::uint32_t side = 64;
    @autoreleasepool {
        const auto ways = brushed(side, std::array{Warp_stroke{.center = {0.5F, 0.5F}, .travel = {0.5F, 0.0F}, .radius = 0.15F, .falloff = 2.0F}});
        const auto place = [&](std::uint32_t x) { return (static_cast<float>(x) + 0.5F) / side + ways[(side / 2U * side) + x][0]; };
        CHECK(std::ranges::all_of(std::views::indices(side - 1U), [&](std::uint32_t x) { return place(x + 1U) > place(x); }));
        CHECK(place(46) < 0.35F);
    }
}

TEST_CASE("A stroke that freezes holds against the strokes after it alone", "[gpu][warp]") {
    const Warp_stroke before{.center = {0.5F, 0.5F}, .travel = {0.0F, 0.02F}, .radius = 0.4F, .falloff = 2.0F};
    const Warp_stroke freeze{.center = {0.5F, 0.5F}, .radius = 0.2F, .frozen = 1.0F};
    const Warp_stroke after{.center = {0.5F, 0.5F}, .travel = {0.02F, 0.0F}, .radius = 0.4F, .falloff = 2.0F};
    @autoreleasepool {
        const auto held = brushed(9, std::array{before, freeze, after});
        const auto loose = brushed(9, std::array{before, after});
        CHECK_THAT(std::span{held[40]}.first<2>(), Catch::Matchers::RangeEquals(std::array{0.0F, -0.02F}, test::Tolerance{.absolute = 1e-3}));
        CHECK_THAT(std::span{loose[40]}.first<2>(), Catch::Matchers::RangeEquals(std::array{-0.02F, -0.02F}, test::Tolerance{.absolute = 1e-3}));
    }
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
        const auto sampling = sampled(metal_wrap_mode_code_clamp);
        const Warp_regions regions{.width = side, .height = side, .source_width = side, .source_height = side, .tile = tile, .cuts = tile};
        std::ranges::for_each(std::views::enumerate(moments), [&](const auto& row) {
            const auto& [map, moment] = row;
            image.each_pixel(traced(image, "imaging_warp_regions", regions, moment, {{.index = 1, .texture = nil}}), [&](NSUInteger x, NSUInteger y, const auto& read) {
                constexpr float slack = 0.1F;
                const std::array low{static_cast<float>(x * tile), static_cast<float>(y * tile)};
                const auto reach =
                    imaging_warp_reach(&sampling, moment.data(), moment.size(), packed_float2{float{side}, float{side}}, {.low = {low[0], low[1]}, .high = {low[0] + tile, low[1] + tile}});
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
    const auto sampling = sampled(metal_wrap_mode_code_clamp);
    const auto moment = chained(shifted(-20, 0, warp_edge_black), shifted(3));
    const auto reach = imaging_warp_reach(&sampling, moment.data(), moment.size(), {64.0F, 64.0F}, {.low = {0.0F, 0.0F}, .high = {8.0F, 64.0F}});
    CHECK(reach.source.high.x < reach.source.low.x);
    CHECK((std::array{reach.farthest.x, reach.farthest.y} == std::array{0.0F, 0.0F}));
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
        CHECK_THAT(along(pinned.matrix.rows[0].x, pinned.matrix.rows[1].x, pinned.matrix.rows[3].x) / depth, Catch::Matchers::WithinAbs(double{to.x}, 1e-2));
        CHECK_THAT(along(pinned.matrix.rows[0].y, pinned.matrix.rows[1].y, pinned.matrix.rows[3].y) / depth, Catch::Matchers::WithinAbs(double{to.y}, 1e-2));
    });
    const Warp_corners crossed{.places = {{0, 0}, {256, 192}, {256, 0}, {0, 192}}};
    CHECK(warp_pinned(facade, crossed).fits == 0U);
}

}
