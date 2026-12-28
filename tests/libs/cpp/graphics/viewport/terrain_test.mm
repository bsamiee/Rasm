#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <initializer_list>
#include <limits>
#include <numbers>
#include <vector>

#include "metal/operation.hpp"
#include "scene.hpp"

extern "C" {
#include "graphics/shading/camera.h"
#include "graphics/viewport/plans.h"
#include "graphics/viewport/terrain.h"
#include "graphics/viewport/view.h"
#include "graphics/viewport/visibility.h"
}

namespace viewport {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

using test::metal::Supplied;

constexpr float half_width = 1.6F;
constexpr float floor_height = -10;

struct Ground {
    float (*height)(float, float);
    std::uint32_t cells{32U};
    Scene scene{};

    auto cell() const -> float { return 2 * half_width / static_cast<float>(cells); }

    auto view(bool mapped) const -> viewport_terrain_view {
        return {
            .terrain =
                {.camera = scene.camera(),
                    .plane = {.origin = {.x = -half_width, .y = half_width, .z = floor_height}, .across = {.x = 1, .y = 0, .z = 0}, .up = {.x = 0, .y = 1, .z = 0}},
                    .cell = {cell(), cell()},
                    .rise = 1,
                    .steps = viewport_terrain_most_steps,
                    .identity = {.object = 1, .material = 2}},
            .exposure = {.camera = scene.camera(), .up = {.x = 0, .y = 0, .z = 1}, .reading = viewport_exposure_reading_received, .rim = 1, .rays = 1, .lift = 0.001F, .reach = 100},
            .columns = cells,
            .rows = cells,
            .mapped = mapped ? 1U : 0U
        };
    }

    auto heights() const -> Supplied {
        const auto at = [this](std::uint32_t place) { return ((static_cast<float>(place) + 0.5F) * cell()) - half_width; };
        const auto stored = [&](std::uint32_t column, std::uint32_t row) { return std::array{height(at(column), -at(row)), 0.0F, 0.0F, 1.0F}; };
        return {.role = viewport_terrain_role_heights, .object = scene.stage.plane({.width = cells, .height = cells}, stored)};
    }

    auto read(const viewport_terrain_view& seen, viewport_terrain_role role, std::initializer_list<Supplied> supplied) const -> std::vector<std::array<float, 4>> {
        return scene.stage.picture(viewport_terrain_plan, seen, role, supplied);
    }
};

auto wave(float x, float y) -> float { return (0.3F * std::sin(2 * x)) + (0.2F * y); }

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Terrain drawn larger than its grid keeps the slope between two heights", "[gpu]") {
    const Ground ground{.height = [](float x, float y) static { return (0.5F * x) - (0.25F * y); }, .cells = 8U};
    const auto heights = ground.heights();
    const auto turned = ground.read(ground.view(true), viewport_terrain_role_normals, {heights});
    const float length = std::hypot(0.5F, 0.25F, 1.0F);
    ground.scene.each_pixel(ground.read(ground.view(true), viewport_terrain_role_positions, {heights}), [&](std::uint32_t x, std::uint32_t y, const std::array<float, 4>& texel) {
        const bool inside = std::min(x, y) >= 8U && std::max(x, y) < 24U;
        const auto& normal = turned[(y * ground.scene.side) + x];
        CAPTURE(x, y);
        CHECK(texel[3] == 1.0F);
        CHECK((!inside || std::abs(texel[2] - ((0.5F * texel[0]) - (0.25F * texel[1]) + floor_height)) < 1e-3F));
        CHECK((!inside || (std::abs(normal[0] + (0.5F / length)) < 1e-3F && std::abs(normal[1] - (0.25F / length)) < 1e-3F)));
    });
}

TEST_CASE("A map passes through every height, and a missing one leaves a hole of its own size", "[gpu]") {
    const Ground ground{.height = [](float x, float y) static { return x > 0.4F && x < 0.5F && y > 0.4F && y < 0.5F ? std::numeric_limits<float>::quiet_NaN() : wave(x, y); }};
    ground.scene.each_pixel(ground.read(ground.view(true), viewport_terrain_role_positions, {ground.heights()}), [&](std::uint32_t x, std::uint32_t y, const std::array<float, 4>& texel) {
        const float height = ground.height(ground.scene.x(x), ground.scene.y(y));
        CAPTURE(x, y);
        CHECK((std::isnan(height) ? texel[3] == 0.0F : texel[3] == 1.0F && std::abs(texel[2] - floor_height - height) < 1e-4F));
    });
}

TEST_CASE("Seen straight down, terrain lies where its map puts it", "[gpu]") {
    const auto cells = GENERATE(1U, 37U);
    CAPTURE(cells);
    const Ground ground{.height = wave, .cells = cells};
    const auto heights = ground.heights();
    const auto map = ground.read(ground.view(true), viewport_terrain_role_positions, {heights});
    ground.scene.each_pixel(ground.read(ground.view(false), viewport_terrain_role_positions, {heights}), [&](std::uint32_t x, std::uint32_t y, const std::array<float, 4>& texel) {
        const auto& expected = map[(y * ground.scene.side) + x];
        CAPTURE(x, y);
        CHECK_THAT(texel[0], Catch::Matchers::WithinAbs(expected[0], 1e-4));
        CHECK_THAT(texel[2], Catch::Matchers::WithinAbs(expected[2], 1e-3));
    });
}

TEST_CASE("Through a fisheye, ground lies where the angle of each pixel meets it, lit from above, and is missing past the sweep of the lens", "[gpu]") {
    constexpr float height = 1;
    constexpr float widest = 0.8F;
    const Ground ground{.height = [](float, float) static { return 0.0F; }};
    const auto side = ground.scene.side;
    const viewport_sun noon{.direction = {.x = 0, .y = 0, .z = 1}, .light = 1};
    auto view = ground.view(false);
    view.terrain.camera.camera.view_to_world.rows[3] = {0, 0, floor_height + height, 1};
    view.terrain.camera.camera.lens = {.kind = shading_camera_projection_fisheye, .width = side, .height = side, .size = {2, 2}, .sweep = 2 * widest};
    view.exposure.camera = view.terrain.camera;
    view.exposure.suns = 1;
    view.suns = &noon;
    const auto heights = ground.heights();
    const auto lit = ground.read(view, viewport_terrain_role_exposure, {heights});
    ground.scene.each_pixel(ground.read(view, viewport_terrain_role_positions, {heights}), [&](std::uint32_t x, std::uint32_t y, const std::array<float, 4>& texel) {
        const float across = ground.scene.x(x) / half_width;
        const float up = ground.scene.y(y) / half_width;
        const float angle = std::hypot(across, up);
        const float reach = height * std::tan(angle) / angle;
        CAPTURE(x, y, angle);
        CHECK(texel[3] == (angle < widest ? 1.0F : 0.0F));
        CHECK(lit[(y * side) + x][0] == (angle < widest ? 1.0F : 0.0F));
        CHECK((angle >= widest || (std::abs(texel[0] - (reach * across)) < 1e-3F && std::abs(texel[1] - (reach * up)) < 1e-3F)));
    });
}

TEST_CASE("A ridge shades the ground, or a table that stands there, as far behind it as it rises above them at half a right angle, however many suns add up", "[gpu]") {
    constexpr float diagonal = std::numbers::sqrt2_v<float> / 2;
    constexpr float ridge = 0.8F;
    const auto table = GENERATE(0.0F, 0.5F);
    const auto count = GENERATE(std::uint32_t{viewport_exposure_most_rays}, viewport_exposure_most_rays + 1U);
    CAPTURE(table, count);
    const Ground ground{.height = [](float x, float) static { return x > 0 && x < 0.3F ? ridge : 0.0F; }};
    const std::vector suns(count, viewport_sun{.direction = {.x = diagonal, .y = 0, .z = diagonal}, .light = 1.5F});
    auto view = ground.view(true);
    view.suns = suns.data();
    view.exposure.suns = count;
    const auto heights = ground.heights();
    const auto before = ground.scene.even(viewport_terrain_role_before, {2, 2, 0, 1});
    const auto top = ground.scene.placed([=](float, float) { return floor_height + table; }, viewport_terrain_role_positions);
    const auto upward = ground.scene.even(viewport_terrain_role_normals, {0, 0, 1, 0});
    const auto hours = table > 0 ? ground.read(view, viewport_terrain_role_exposure, {heights, before, top, upward}) : ground.read(view, viewport_terrain_role_exposure, {heights, before});
    ground.scene.each_pixel(hours, [&](std::uint32_t x, std::uint32_t y, const std::array<float, 4>& texel) {
        const float at = ground.scene.x(x);
        const float reach = ridge - table;
        const bool shaded = at < -0.1F && at > 0.1F - reach;
        const bool lit = at < -0.2F - reach || at > 0.5F;
        CAPTURE(x, y, at);
        CHECK((!shaded || texel[0] == 2.0F));
        CHECK((!lit || std::abs(texel[0] - 2 - (1.5F * static_cast<float>(count))) < 1e-4F));
    });
}

}
