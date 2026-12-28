#import <Metal/MTLTexture.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <array>
#include <cmath>
#include <cstdint>
#include <initializer_list>
#include <limits>
#include <numbers>
#include <string_view>
#include <vector>

#include "graphics/imaging/surface.hpp"
#include "metal/image.hpp"
#include "metal/operation.hpp"

extern "C" {
#include "graphics/scheduling/plan.h"
#include "graphics/viewport/plans.h"
#include "graphics/viewport/terrain.h"
#include "graphics/viewport/view.h"
#include "graphics/viewport/visibility.h"
}

namespace imaging {

namespace {

using test::metal::Operation_stage;
using test::metal::Supplied;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::uint32_t side = 32U;
constexpr float half_width = 1.6F;
constexpr float floor_height = -10;

// --- [FIXTURES] ------------------------------------------------------------------------

struct Ground {
    const Image& image;
    std::uint32_t cells;
    float (*height)(float, float);
    Operation_stage stage{side, side};

    auto cell() const -> float { return 2 * half_width / static_cast<float>(cells); }

    auto heights() const -> Supplied {
        const auto at = [this](std::uint32_t place) { return ((static_cast<float>(place) + 0.5F) * cell()) - half_width; };
        return {.role = viewport_terrain_role_heights, .object = stage.plane({.width = cells, .height = cells}, [&](std::uint32_t column, std::uint32_t row) {
                    return std::array{height(at(column), -at(row)), 0.0F, 0.0F, 1.0F};
                })};
    }

    auto view(bool mapped) const -> viewport_terrain_view {
        const shading_camera_view camera{.camera = Surface{.image = image}.camera(), .depth = {.scale = 1}, .jitter = {}};
        return {
            .suns = nullptr,
            .terrain =
                {.camera = camera,
                    .plane = {.origin = {.x = -half_width, .y = half_width, .z = floor_height}, .across = {.x = 1, .y = 0, .z = 0}, .up = {.x = 0, .y = 1, .z = 0}},
                    .cell = {cell(), cell()},
                    .rise = 1,
                    .steps = viewport_terrain_most_steps,
                    .identity = {.object = 1, .material = 2, .cut = 0}},
            .exposure =
                {.camera = camera,
                    .up = {.x = 0, .y = 0, .z = 1},
                    .reading = viewport_exposure_reading_received,
                    .suns = 0,
                    .rim = 1,
                    .falloff = 0,
                    .rays = 1,
                    .contrast = 0,
                    .lift = 0.001F,
                    .reach = 100,
                    .mask = 0,
                    .sequence = 0,
                    .whole = 0},
            .columns = cells,
            .rows = cells,
            .mapped = mapped ? 1U : 0U
        };
    }

    auto read(const viewport_terrain_view& seen, viewport_terrain_role role, std::initializer_list<Supplied> supplied) const -> std::vector<std::array<float, 4>> {
        return stage.picture(viewport_terrain_plan, seen, role, supplied);
    }

    auto across(NSUInteger column) const -> float { return Surface{.image = image}.x(column); }
};

auto wave(float x, float y) -> float { return (0.3F * std::sin(2 * x)) + (0.2F * y); }

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Terrain drawn larger than its grid keeps the slope between two heights", "[gpu]") {
    const auto mapped = GENERATE(true, false);
    CAPTURE(mapped);
    with_image(side, side, [&](const Image& image) {
        const Ground ground{.image = image, .cells = 8U, .height = [](float x, float y) static { return (0.5F * x) - (0.25F * y); }};
        const auto heights = ground.heights();
        const auto view = ground.view(mapped);
        const auto placed = ground.read(view, viewport_terrain_role_positions, {heights});
        const auto turned = ground.read(view, viewport_terrain_role_normals, {heights});
        const float length = std::hypot(0.5F, 0.25F, 1.0F);
        image.each_pixel(placed, [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            const bool inside = x >= 8U && x < 24U && y >= 8U && y < 24U;
            const auto& normal = turned[(y * side) + x];
            CAPTURE(x, y);
            CHECK(texel[3] == 1.0F);
            CHECK((!inside || std::abs(texel[2] - ((0.5F * texel[0]) - (0.25F * texel[1]) + floor_height)) < 1e-3F));
            CHECK((!inside || (std::abs(normal[0] + (0.5F / length)) < 1e-3F && std::abs(normal[1] - (0.25F / length)) < 1e-3F)));
        });
    });
}

TEST_CASE("A map passes through every height, and a missing one leaves a hole of its own size", "[gpu]") {
    with_image(side, side, [](const Image& image) static {
        const Ground ground{.image = image, .cells = side, .height = [](float x, float y) static {
                                return x > 0.4F && x < 0.5F && y > 0.4F && y < 0.5F ? std::numeric_limits<float>::quiet_NaN() : wave(x, y);
                            }};
        const auto placed = ground.read(ground.view(true), viewport_terrain_role_positions, {ground.heights()});
        image.each_pixel(placed, [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            const float height = ground.height(ground.across(x), -ground.across(y));
            CAPTURE(x, y);
            CHECK((std::isnan(height) ? texel[3] == 0.0F : texel[3] == 1.0F && std::abs(texel[2] - floor_height - height) < 1e-4F));
        });
    });
}

TEST_CASE("Seen straight down, terrain lies where its map puts it", "[gpu]") {
    const auto cells = GENERATE(1U, 16U, 37U);
    CAPTURE(cells);
    with_image(side, side, [&](const Image& image) {
        const Ground ground{.image = image, .cells = cells, .height = wave};
        const auto heights = ground.heights();
        const auto seen = ground.read(ground.view(false), viewport_terrain_role_positions, {heights});
        const auto map = ground.read(ground.view(true), viewport_terrain_role_positions, {heights});
        image.each_pixel(seen, [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            const auto& expected = map[(y * side) + x];
            CAPTURE(x, y);
            CHECK_THAT(texel[0], Catch::Matchers::WithinAbs(expected[0], 1e-4));
            CHECK_THAT(texel[2], Catch::Matchers::WithinAbs(expected[2], 1e-3));
        });
    });
}

TEST_CASE("Through a fisheye, ground lies where the angle of each pixel meets it, lit from above, and is missing past the sweep of the lens", "[gpu]") {
    with_image(side, side, [](const Image& image) static {
        constexpr float height = 1;
        constexpr float widest = 0.8F;
        const Ground ground{.image = image, .cells = side, .height = [](float, float) static { return 0.0F; }};
        const viewport_sun noon{.direction = {.x = 0, .y = 0, .z = 1}, .light = 1};
        auto view = ground.view(false);
        view.terrain.camera.camera.view_to_world.rows[3] = {0, 0, floor_height + height, 1};
        view.terrain.camera.camera.lens = {.kind = shading_camera_projection_fisheye, .width = side, .height = side, .size = {2, 2}, .sweep = 2 * widest};
        view.exposure.camera = view.terrain.camera;
        view.exposure.suns = 1;
        view.suns = &noon;
        const auto heights = ground.heights();
        const auto placed = ground.read(view, viewport_terrain_role_positions, {heights});
        const auto lit = ground.read(view, viewport_terrain_role_exposure, {heights});
        image.each_pixel(placed, [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            const auto turned = [](NSUInteger place) static { return ((2 * (static_cast<float>(place) + 0.5F)) / static_cast<float>(side)) - 1; };
            const float across = turned(x);
            const float up = -turned(y);
            const float angle = std::hypot(across, up);
            const float reach = height * std::tan(angle) / angle;
            CAPTURE(x, y, angle);
            CHECK(texel[3] == (angle < widest ? 1.0F : 0.0F));
            CHECK(lit[(y * side) + x][0] == (angle < widest ? 1.0F : 0.0F));
            CHECK((angle >= widest || (std::abs(texel[0] - (reach * across)) < 1e-3F && std::abs(texel[1] - (reach * up)) < 1e-3F)));
        });
    });
}

TEST_CASE("A ridge shades the ground behind it as far as its height reaches at half a right angle, however many suns add up", "[gpu]") {
    const auto count = GENERATE(1U, std::uint32_t{viewport_exposure_most_rays}, viewport_exposure_most_rays + 1U, 40U);
    CAPTURE(count);
    with_image(side, side, [&](const Image& image) {
        constexpr float diagonal = std::numbers::sqrt2_v<float> / 2;
        const Ground ground{.image = image, .cells = side, .height = [](float x, float) static { return x > 0 && x < 0.3F ? 0.8F : 0.0F; }};
        const std::vector suns(count, viewport_sun{.direction = {.x = diagonal, .y = 0, .z = diagonal}, .light = 1.5F});
        auto view = ground.view(true);
        view.suns = suns.data();
        view.exposure.suns = count;
        const auto heights = ground.heights();
        const auto earlier = ground.stage.plane([](std::uint32_t, std::uint32_t) static { return std::array{2.0F, 2.0F, 0.0F, 1.0F}; });
        const auto hours = ground.read(view, viewport_terrain_role_exposure, {heights, {.role = viewport_terrain_role_before, .object = earlier}});
        const float whole = 1.5F * static_cast<float>(count);
        image.each_pixel(hours, [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            const float at = ground.across(x);
            const bool shaded = at < -0.15F && at > -0.6F;
            const bool lit = at < -1.0F || at > 0.5F;
            CAPTURE(x, y, at);
            CHECK((!shaded || texel[0] == 2.0F));
            CHECK((!lit || std::abs(texel[0] - 2 - whole) < 1e-4F));
        });
    });
}

TEST_CASE("A surface standing on the ground takes the shadow of a ridge at its own height", "[gpu]") {
    with_image(side, side, [](const Image& image) static {
        constexpr float diagonal = std::numbers::sqrt2_v<float> / 2;
        constexpr float table = 0.5F;
        const Ground ground{.image = image, .cells = side, .height = [](float x, float) static { return x > 0 && x < 0.3F ? 0.8F : 0.0F; }};
        const viewport_sun sun{.direction = {.x = diagonal, .y = 0, .z = diagonal}, .light = 1};
        auto view = ground.view(true);
        view.suns = &sun;
        view.exposure.suns = 1;
        const auto top = ground.stage.plane([&](std::uint32_t x, std::uint32_t y) { return std::array{ground.across(x), -ground.across(y), floor_height + table, 1.0F}; });
        const auto upward = ground.stage.plane([](std::uint32_t, std::uint32_t) static { return std::array{0.0F, 0.0F, 1.0F, 0.0F}; });
        const auto light =
            ground.read(view, viewport_terrain_role_exposure, {ground.heights(), {.role = viewport_terrain_role_positions, .object = top}, {.role = viewport_terrain_role_normals, .object = upward}});
        image.each_pixel(light, [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            const float at = ground.across(x);
            CAPTURE(x, y, at);
            CHECK((at < -0.2F || at > 0 || texel[0] == 0.0F));
            CHECK((at > -0.45F || texel[0] == 1.0F));
        });
    });
}

TEST_CASE("A terrain without its heights or with more suns than it was handed is refused by name", "[viewport]") {
    const scheduling_request request{.width = side, .height = side, .kept = 0U, .held = 0U, .wanted = 0U};
    scheduling_refusal refusal{};
    viewport_terrain_view view{};
    view.columns = side;
    CHECK(viewport_terrain_plan(&view, &request, nullptr, 0U, &refusal) == 0U);
    CHECK(std::string_view{refusal.control} == "rows");
    view.rows = side;
    view.exposure.suns = 1U;
    CHECK(viewport_terrain_plan(&view, &request, nullptr, 0U, &refusal) == 0U);
    CHECK(std::string_view{refusal.control} == "exposure.suns");
}

}
