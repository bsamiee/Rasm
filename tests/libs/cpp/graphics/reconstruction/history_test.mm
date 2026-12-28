#import <Metal/Metal.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <initializer_list>
#include <limits>
#include <random>
#include <ranges>
#include <string_view>
#include <vector>

#include "graphics/reconstruction/history.h"
#include "graphics/session/session.h"
#include "graphics/shading/camera.h"
#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

namespace graphics::reconstruction {

namespace {

using Catch::Matchers::RangeEquals;
using test::Tolerance;
using test::metal::Operation_stage;
using test::metal::Picture_size;
using test::metal::Supplied;

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto endless = std::numeric_limits<float>::infinity();
constexpr std::uint32_t side = 8U;
constexpr float meters = 2.0F;
constexpr std::array<float, 4> red{1.0F, 0.1F, 0.1F, 1.0F};
constexpr std::array<float, 4> gray{0.29134F, 0.29134F, 0.29134F, 1.0F};

constexpr auto level(float light) -> std::array<float, 4> { return {light, light, light, 1.0F}; }

constexpr auto checkered(std::uint32_t x, std::uint32_t y) -> float { return (x + y) % 2U == 0U ? 0.5F : 1.5F; }

auto camera(shading_camera_projection kind, float across) -> shading_camera_pose {
    const auto size = kind == shading_camera_projection_orthographic ? 8.0F : 2.0F;
    return {.view_to_world = {.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {across, 0, 0, 1}}}, .lens = {.kind = kind, .width = side, .height = side, .size = {size, size}}};
}

auto inside(std::invocable<std::uint32_t, std::uint32_t> auto value) -> std::vector<float> {
    constexpr auto kept = side - 2U;
    return std::views::indices(kept * kept) | std::views::transform([&](std::uint32_t at) { return std::invoke(value, at % kept + 1U, at / kept + 1U); }) | std::ranges::to<std::vector<float>>();
}

auto inside(const std::vector<std::array<float, 4>>& texels, std::size_t channel = 0U) -> std::vector<float> {
    return inside([&](std::uint32_t x, std::uint32_t y) { return texels[y * side + x][channel]; });
}

struct View {
    Operation_stage stage{side, side};
    Frame_history history = [] {
        auto counting = frame_history_live;
        counting.accumulation = {.interval = 0.0F, .half_life = 1.0F, .response = 0.0F, .clip = endless, .certainty = endless, .separation = 0.1F, .turn = 0.5F, .exposure = 1.0F};
        counting.view.current.depth = {.scale = 1.0F, .empty = endless};
        counting.frames = 4096.0F;
        counting.rounds = 0U;
        return counting;
    }();

    View() { stage.stream.reset(graphics_stream_create()); }

    template <typename Texel>
    auto picture(MTLPixelFormat format, std::invocable<std::uint32_t, std::uint32_t> auto texel) const -> id<MTLTexture> {
        const auto [width, height] = stage.size;
        const auto texels =
            std::views::indices(width * height) | std::views::transform([&](std::uint32_t at) { return std::invoke(texel, at % width, at / width); }) | std::ranges::to<std::vector<Texel>>();
        MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:width height:height mipmapped:NO];
        descriptor.storageMode = MTLStorageModeShared;
        const id<MTLTexture> made = [stage.device newTextureWithDescriptor:descriptor];
        REQUIRE(made != nil);
        [made replaceRegion:MTLRegionMake2D(0U, 0U, width, height) mipmapLevel:0U withBytes:texels.data() bytesPerRow:width * sizeof(Texel)];
        return made;
    }

    auto depth(std::invocable<std::uint32_t, std::uint32_t> auto distance) const -> Supplied { return {.role = history_role_depth, .object = picture<float>(MTLPixelFormatDepth32Float, distance)}; }

    auto flat(float distance = meters) const -> Supplied {
        return depth([distance](std::uint32_t, std::uint32_t) { return distance; });
    }

    auto plane(history_role role, std::invocable<std::uint32_t, std::uint32_t> auto texel) const -> Supplied { return {.role = role, .object = stage.plane(texel)}; }

    auto plane(history_role role, std::array<float, 4> texel) const -> Supplied {
        return plane(role, [texel](std::uint32_t, std::uint32_t) { return texel; });
    }

    auto read(history_role role, std::initializer_list<Supplied> supplied) const -> std::vector<std::array<float, 4>> { return stage.picture(reconstruction_history_plan, history, role, supplied); }

    auto shown(const auto& light) const -> std::vector<std::array<float, 4>> { return read(history_role_picture, {plane(history_role_light, light), flat()}); }
};

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A view is the mean of its frames, forgets half of them in one half life at any frame rate, and starts anew after a cut or behind what moved away", "[gpu][reconstruction]") {
    const auto [event, size, frames, drawn, interval, exposure, distance, cut, want] = GENERATE(table<std::string_view, Picture_size, float, int, float, float, float, bool, float>(
        {{"next frame", {side, side}, 64.0F, 1, 0.0F, 1.0F, meters, false, 0.625F},
            {"rest", {side, side}, 4096.0F, 1, 0.0F, 1.0F, meters, false, 0.625F},
            {"resize", {12U, 5U}, 64.0F, 1, 0.0F, 1.0F, meters, false, 0.625F},
            {"half the exposure", {side, side}, 64.0F, 1, 0.0F, 0.5F, meters, false, 0.4375F},
            {"two half lives in one frame", {side, side}, 4096.0F, 1, 2.0F, 1.0F, meters, false, 0.875F},
            {"two half lives in four frames", {side, side}, 4096.0F, 4, 0.5F, 1.0F, meters, false, 0.875F},
            {"another surface", {side, side}, 64.0F, 1, 0.0F, 1.0F, 2.0F * meters, false, 1.0F},
            {"cut", {side, side}, 64.0F, 1, 0.0F, 1.0F, meters, true, 1.0F}}));
    CAPTURE(event);
    @autoreleasepool {
        View view;
        view.history.frames = 64.0F;
        std::ranges::for_each(std::array{0.25F, 1.0F, 0.25F}, [&](float light) { view.shown(level(light)); });
        std::ranges::for_each(std::views::repeat(view.stage.stream.get(), cut ? 1 : 0), graphics_stream_clear);
        view.stage.size = size;
        view.history.frames = frames;
        view.history.accumulation.interval = interval;
        view.history.accumulation.exposure = exposure;
        const auto next = [&] { return view.read(history_role_picture, {view.plane(history_role_light, level(1.0F)), view.flat(distance)}); };
        std::ranges::for_each(std::views::indices(drawn - 1), [&](int) { next(); });
        const auto shown = next();
        CHECK_THAT(shown | std::views::transform([](const auto& texel) static { return texel[0]; }), RangeEquals(std::vector(shown.size(), want), Tolerance{1.0e-4}));
    }
}

TEST_CASE("The finished picture reaches the caller's texture however it is smoothed and averaged, each round of smoothing twice as far", "[gpu][reconstruction]") {
    const auto rounds = GENERATE(0U, 3U);
    const auto antialiasing = GENERATE(0.0F, 0.1F);
    CAPTURE(rounds, antialiasing);
    @autoreleasepool {
        View view;
        view.history.rounds = rounds;
        view.history.antialiasing = antialiasing;
        const auto shown = view.shown([](std::uint32_t x, std::uint32_t y) static { return level(x + y == 0U ? 1.0F : 0.0F); });
        CHECK(shown.front()[0] > shown.back()[0]);
        CHECK((shown.back()[0] > 0.0F) == (rounds == 3U));
    }
}

TEST_CASE("History follows a moving picture by the vectors to its last frame or by its velocity", "[gpu][reconstruction]") {
    constexpr float interval = 0.25F;
    const bool velocity = GENERATE(false, true);
    CAPTURE(velocity);
    @autoreleasepool {
        View view;
        view.history.accumulation.interval = interval;
        view.history.motion.span = velocity ? 1.0F : -1.0F;
        const auto moved = [](std::uint32_t frame) static { return [frame](std::uint32_t x, std::uint32_t) { return level(static_cast<float>((x + side - frame) % side)); }; };
        const auto frame = [&](std::uint32_t at) {
            return view.read(
                history_role_picture, {view.plane(history_role_light, moved(at)), view.plane(history_role_motion, std::array{velocity ? 1.0F / interval : -1.0F, 0.0F, 1.0F, 0.0F}), view.flat()});
        };
        frame(0U);
        frame(1U);
        CHECK_THAT(inside(frame(2U)), RangeEquals(inside([](std::uint32_t x, std::uint32_t) static { return static_cast<float>((x + side - 2U) % side); }), Tolerance{1.0e-4}));
    }
}

TEST_CASE("A steady wall under lamps of one brightness and a point of light stays as drawn, and a lamp that changes color starts anew", "[gpu][reconstruction]") {
    @autoreleasepool {
        View view;
        view.history.rounds = 1U;
        view.history.accumulation.clip = 1.25F;
        view.history.accumulation.certainty = 3.0F;
        const auto wall = [](std::uint32_t x, std::uint32_t y) static { return x == 1U && y == 1U ? level(4.0F) : x < side / 2U ? red : gray; };
        std::ranges::for_each(std::views::indices(7), [&](int) { view.shown(wall); });
        CHECK_THAT(inside(view.shown(wall)), RangeEquals(inside([&](std::uint32_t x, std::uint32_t y) { return wall(x, y)[0]; }), Tolerance{1.0e-4}));
        CHECK_THAT(inside(view.shown(gray)), RangeEquals(inside([](std::uint32_t, std::uint32_t) static { return gray[0]; }), Tolerance{1.0e-4}));
    }
}

TEST_CASE("A dimmed lamp leaves no old light behind, though one sample a pixel hides the change", "[gpu][reconstruction]") {
    @autoreleasepool {
        View view;
        view.history.accumulation.interval = 1.0F;
        view.history.accumulation.half_life = endless;
        view.history.accumulation.response = 3.0F;
        view.history.accumulation.certainty = 3.0F;
        std::mt19937 random{7};
        const auto sampled = [&](float light) { return view.shown([&](std::uint32_t, std::uint32_t) { return level(std::bernoulli_distribution{}(random) ? 2.0F * light : 0.0F); }); };
        std::ranges::for_each(std::views::repeat(1.0F, 60), sampled);
        std::ranges::for_each(std::views::repeat(0.3F, 15), sampled);
        const auto shown = sampled(0.3F);
        const auto light = std::ranges::fold_left(shown, 0.0F, [](float sum, const auto& texel) static { return sum + texel[0]; }) / static_cast<float>(shown.size());
        CHECK_THAT(light, Catch::Matchers::WithinAbs(0.3, 0.15));
    }
}

TEST_CASE("A pixel with short history borrows light from its own surface alone, seen straight on or at a slant", "[gpu][reconstruction]") {
    const auto count = GENERATE(1, 40);
    const auto slant = GENERATE(0.0F, 0.05F);
    CAPTURE(count, slant);
    @autoreleasepool {
        View view;
        view.history.rounds = 1U;
        view.history.accumulation.separation = 0.01F;
        const auto near = [](std::uint32_t x) static { return x < side / 2U; };
        const auto frame = [&] {
            return view.read(history_role_picture,
                {view.plane(history_role_light, [&](std::uint32_t x, std::uint32_t y) { return level(near(x) ? checkered(x, y) : 10.0F); }),
                    view.depth([&](std::uint32_t x, std::uint32_t) { return (near(x) ? 2.0F : 5.0F) / (1.0F - slant * static_cast<float>(x)); })});
        };
        std::ranges::for_each(std::views::indices(count - 1), [&](int) { frame(); });
        CHECK_THAT(inside(frame()), RangeEquals(inside([&](std::uint32_t x, std::uint32_t y) { return !near(x) ? 10.0F : count > 1 ? checkered(x, y) : 1.0F; }), Tolerance{1.0e-4}));
    }
}

TEST_CASE("The pattern of a material stays as it was drawn while the light on it is cleaned", "[gpu][reconstruction]") {
    @autoreleasepool {
        View view;
        view.history.rounds = 1U;
        const auto pattern = [](std::uint32_t x) static { return x % 2U == 0U ? 0.8F : 0.2F; };
        const auto shown = view.read(history_role_picture,
            {view.plane(history_role_light, [&](std::uint32_t x, std::uint32_t y) { return level(pattern(x) * checkered(x, y)); }),
                view.plane(history_role_diffuse_albedo, [&](std::uint32_t x, std::uint32_t) { return level(pattern(x)); }),
                view.flat()});
        CHECK_THAT(inside(shown), RangeEquals(inside([&](std::uint32_t x, std::uint32_t) { return pattern(x); }), Tolerance{1.0e-3}));
    }
}

TEST_CASE("A frame's motion leads each pixel to where its object stood and drops history nothing leads to", "[gpu][reconstruction]") {
    @autoreleasepool {
        constexpr auto carried = [](std::uint32_t x) static { return x < side / 2U; };
        const auto carry = [](float across, float toward) static { return metal_packed_float4x4{.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {across, 0, toward, 1}}}; };
        const std::array objects{
            Object_motion{.previous_from_current = carry(5.0F, 0.0F), .first = 0U, .count = 2U},
            Object_motion{.previous_from_current = carry(1.0F, -0.5F), .first = 2U, .count = 3U, .reactivity = 0.25F}
        };
        View view;
        view.history.view.current.camera = camera(shading_camera_projection_orthographic, 0.0F);
        view.history.view.previous = camera(shading_camera_projection_orthographic, -2.0F);
        view.history.view.objects = static_cast<std::uint32_t>(objects.size());
        const auto numbered = view.picture<std::uint32_t>(MTLPixelFormatR32Uint, [&](std::uint32_t x, std::uint32_t y) { return carried(x) ? 2U + y % 3U : 7U; });
        const auto asked = [&](history_role role) {
            return view.read(role, {view.flat(), {.role = history_role_identifiers, .object = numbered}, {.role = history_role_objects, .object = view.stage.buffer(objects)}});
        };
        const auto motion = asked(history_role_motion);
        CHECK_THAT(inside(motion), RangeEquals(inside([&](std::uint32_t x, std::uint32_t) { return carried(x) ? 3.0F : 2.0F; }), Tolerance{1.0e-4}));
        CHECK_THAT(inside(motion, 2U), RangeEquals(inside([&](std::uint32_t x, std::uint32_t) { return carried(x) ? 0.75F : 1.0F; }), Tolerance{1.0e-4}));
        CHECK_THAT(inside(motion, 3U), RangeEquals(inside([&](std::uint32_t x, std::uint32_t) { return carried(x) ? 0.5F : 0.0F; }), Tolerance{1.0e-4}));
        CHECK_THAT(inside(asked(history_role_reactive)), RangeEquals(inside([&](std::uint32_t x, std::uint32_t) { return x + 2U >= side ? 1.0F : carried(x) ? 0.25F : 0.0F; }), Tolerance{1.0e-4}));
    }
}

TEST_CASE("The image in a mirror moves by its own distance behind the glass, and paint by that of the wall", "[gpu][reconstruction]") {
    const bool mirrors = GENERATE(false, true);
    CAPTURE(mirrors);
    @autoreleasepool {
        View view;
        view.history.view.current.camera = camera(shading_camera_projection_rectilinear, 0.0F);
        view.history.view.previous = camera(shading_camera_projection_rectilinear, -1.0F);
        const auto along = [](std::uint32_t x, std::uint32_t y) static {
            const auto tangent = [](std::uint32_t at) static { return (static_cast<float>(at) + 0.5F - 4.0F) / 4.0F; };
            return level(meters * std::hypot(1.0F, tangent(x), tangent(y)));
        };
        const auto motion = view.read(history_role_motion,
            {view.flat(),
                view.plane(history_role_normal, {0.0F, 0.0F, 1.0F, 0.0F}),
                view.plane(history_role_reflections, along),
                view.plane(history_role_diffuse_albedo, level(mirrors ? 0.0F : 1.0F)),
                view.plane(history_role_specular_albedo, level(mirrors ? 1.0F : 0.0F))});
        CHECK_THAT(inside(motion), RangeEquals(inside([&](std::uint32_t, std::uint32_t) { return mirrors ? 1.0F : 2.0F; }), Tolerance{1.0e-3}));
        CHECK_THAT(inside(motion, 3U), RangeEquals(inside([](std::uint32_t, std::uint32_t) static { return 0.0F; }), Tolerance{1.0e-4}));
    }
}

}
