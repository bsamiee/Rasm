#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <ranges>
#include <span>
#include <string_view>
#include <vector>

#include "metal/image.hpp"
#include "surface.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/relighting.h"
}

namespace imaging {

// --- [VALUES] --------------------------------------------------------------------------

constexpr shading_camera_depth metered{.scale = 1.0F, .offset = 0.0F, .empty = std::numeric_limits<float>::infinity(), .reciprocal = 0U};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto relighting = [](const Image& image, shading_camera_depth coding, float retained, std::uint32_t lamps) static {
    return Relighting{
        .view = {.camera = Surface{.image = image}.camera(), .depth = coding, .jitter = {}},
        .level = {.x = 1, .y = 1, .z = 1},
        .retained = retained,
        .ambient = {.x = 1, .y = 1, .z = 1},
        .discontinuity = 0.5F,
        .shadow_bias = 0.01F,
        .roughness = 0.5F,
        .lamps = lamps
    };
};

constexpr auto planned = [](const Relit_scene& scene, const scheduling_request& request) static {
    std::vector<std::byte> storage(imaging_relight_plan(&scene, &request, nullptr, 0U, nullptr));
    REQUIRE(!storage.empty());
    REQUIRE(imaging_relight_plan(&scene, &request, storage.data(), storage.size(), nullptr) == storage.size());
    const auto& plan = *static_cast<const scheduling_plan*>(__builtin_assume_aligned(storage.data(), alignof(scheduling_plan)));
#pragma clang unsafe_buffer_usage begin
    const std::span passes{plan.passes, plan.pass_count};
#pragma clang unsafe_buffer_usage end
    return std::ranges::count(passes, std::string_view{"imaging_present_light"}, [](const scheduling_pass& pass) static { return std::string_view{pass.function}; });
};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("An old shadow leaves the picture before a new lamp is lit", "[gpu][depth]") {
    constexpr NSUInteger side = 8;
    with_image(side, side, [](const Image& image) static {
        constexpr std::array paint{0.6F, 0.4F, 0.2F};
        const auto shade = [](NSUInteger x) static { return x < side / 2 ? 0.25F : 1.0F; };
        const auto scene = image.plane(side, side, [&](NSUInteger x, NSUInteger) { return std::array{paint[0] * shade(x), paint[1] * shade(x), paint[2] * shade(x), 1.0F}; });
        const auto light = image.plane(side, side, [&](NSUInteger x, NSUInteger) { return std::array{shade(x), shade(x), shade(x), 1.0F}; });
        const auto depth = image.solid({10, 0, 0, 1}, side, side);
        const auto normals = image.solid({0, 0, 1, 0}, side, side);
        const Relighting_lamp lamp{.place = {.x = 0, .y = 0.3F, .z = 1}, .range = 0, .radiance = {.x = 1, .y = 1, .z = 1}};
        const auto relit_with = [&](const Relighting& settings) {
            return image.pass(
                {.entry = "imaging_relight",
                    .buffers = {{.index = 0, .buffer = image.uniform(settings)}, {.index = 1, .buffer = image.uniform(lamp)}},
                    .textures = {{.index = 1, .texture = scene}, {.index = 2, .texture = depth}, {.index = 3, .texture = normals}, {.index = 5, .texture = light}}});
        };
        auto dusk = relighting(image, metered, 0.0F, 0U);
        dusk.ambient = {.x = 0.2F, .y = 0.25F, .z = 0.6F};
        const std::array dim{paint[0] * dusk.ambient.x, paint[1] * dusk.ambient.y, paint[2] * dusk.ambient.z, 1.0F};
        image.each_pixel(relit_with(dusk), [&](NSUInteger, NSUInteger, const auto& texel) { CHECK_THAT(texel, Catch::Matchers::RangeEquals(dim, test::Tolerance{.absolute = 1e-4})); });
        const auto relit = relit_with(relighting(image, metered, 0.0F, 1U));
        const auto lit = relit.back();
        CHECK(lit[0] > paint[0]);
        image.each_pixel(relit, [&](NSUInteger x, NSUInteger y, const auto& texel) {
            CAPTURE(x, y);
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(lit, test::Tolerance{.absolute = 1e-4}));
        });
    });
}

TEST_CASE("A full table of lamps adds its first, last and only light as one lamp does", "[gpu][depth]") {
    constexpr NSUInteger side = 8;
    with_image(side, side, [](const Image& image) static {
        const auto relit = [&](std::uint32_t lamps, auto share) {
            const auto lamp = [&](std::uint32_t row) {
                return Relighting_lamp{.place = {.x = 0.3F, .y = 0.2F, .z = 1}, .range = 0, .radiance = {.x = 0.8F * share(row), .y = 0.6F * share(row), .z = 0.4F * share(row)}};
            };
            const auto rows = checked(image.gpu.upload(std::views::indices(lamps) | std::views::transform(lamp) | std::ranges::to<std::vector>()));
            return image.pass(
                {.entry = "imaging_relight",
                    .buffers = {{.index = 0, .buffer = image.uniform(relighting(image, metered, 1.0F, lamps))}, {.index = 1, .buffer = rows}},
                    .textures = {
                        {.index = 1, .texture = image.solid({0.2F, 0.2F, 0.2F, 1}, side, side)},
                        {.index = 2, .texture = image.solid({10, 0, 0, 1}, side, side)},
                        {.index = 3, .texture = image.solid({0, 0, 1, 0}, side, side)}
                    }});
        };
        constexpr std::uint32_t most = relighting_most_lamps;
        const auto single = relit(1U, [](std::uint32_t) static { return 1.0F; });
        CHECK(single.front()[0] > 0.2F);
        CHECK(relit(most, [](std::uint32_t row) static { return row == 0U || row + 1U == most ? 0.5F : 0.0F; }) == single);
        CHECK(relit(most, [](std::uint32_t row) static { return row == most / 2U ? 1.0F : 0.0F; }) == single);
    });
}

TEST_CASE("Relighting reads a depth buffer as it reads a picture of depth", "[gpu][depth]") {
    constexpr NSUInteger side = 8;
    with_image(side, side, [](const Image& image) static {
        MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:side height:side mipmapped:NO];
        descriptor.storageMode = MTLStorageModePrivate;
        descriptor.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        const id<MTLTexture> buffer = [image.gpu.device() newTextureWithDescriptor:descriptor];
        REQUIRE(buffer != nil);
        constexpr shading_camera_depth coding{.scale = 20.0F, .offset = 0.0F, .empty = 1.0F, .reciprocal = 0U};
        const Relighting_lamp lamp{.place = {.x = 0, .y = 0, .z = -7}, .range = 6, .radiance = {.x = 1, .y = 1, .z = 1}};
        const auto relit = [&](id<MTLTexture> depth, std::vector<Step> leading) {
            return image.pass({.entry = "imaging_relight",
                                  .buffers = {{.index = 0, .buffer = image.uniform(relighting(image, coding, 1.0F, 1U))}, {.index = 1, .buffer = image.uniform(lamp)}},
                                  .textures = {{.index = 1, .texture = image.solid({0.5F, 0.5F, 0.5F, 1}, side, side)}, {.index = 2, .texture = depth}}},
                std::move(leading));
        };
        const auto pictured = relit(image.solid({0.5F, 0, 0, 1}, side, side), {});
        CHECK(pictured.front()[0] > 0.5F);
        CHECK(relit(buffer, {test::metal::Render_pass{.depth = test::metal::Depth_attachment{.texture = buffer, .clear = 0.5}}}) == pictured);
    });
}

TEST_CASE("Present light is estimated only where a caller asks for it and holds none", "[depth]") {
    const Relighting_lamp lamp{.radiance = {.x = 1, .y = 1, .z = 1}};
    const auto passes = [&](float retained, std::uint32_t taps, std::uint64_t also) {
        const Relit_scene scene{.relighting = {.retained = retained, .lamps = 1U}, .present = {.reach = 0.4F, .likeness = 0.08F, .taps = taps}, .lamps = &lamp};
        return planned(scene, {.width = 64U, .height = 64U, .held = (1U << relighting_role_scene) | (1U << relighting_role_depth) | also});
    };
    CHECK(passes(0.0F, 96U, 0U) == 4);
    CHECK(passes(0.0F, 0U, 0U) == 0);
    CHECK(passes(0.0F, 96U, 1U << relighting_role_light) == 0);
    CHECK(passes(1.0F, 96U, 1U << relighting_role_albedo) == 0);
}

}
