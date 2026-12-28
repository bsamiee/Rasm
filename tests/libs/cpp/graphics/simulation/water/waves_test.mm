#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <ranges>
#include <span>
#include <vector>

#include "../library.hpp"
#include "graphics/simulation/waves.h"

namespace {

using test::metal::checked;
using test::simulation::done;
using test::simulation::Library;
using test::simulation::made;
using test::simulation::World;

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(Library, "ripples leave through open sides and stay between closed ones", "[native][gpu][simulation]") {
    const auto side = GENERATE(simulation_side_open, simulation_side_closed);
    constexpr auto cells = 64UZ;
    const simulation_domain pond{.size = {.x = 1.0F, .y = 1.0F, .z = 1.0F / float{cells}}, .lower = {side, side, simulation_side_closed}, .upper = {side, side, simulation_side_closed}};
    const auto drop = std::views::indices(cells * cells) | std::views::transform([](std::size_t cell) static {
        const auto x = (float(cell % cells) + 0.5F) / float{cells} - 0.5F;
        const auto row = cell / cells;
        const auto y = (float(row) + 0.5F) / float{cells} - 0.5F;
        return 200.0F * std::exp(-(x * x + y * y) / 0.004F);
    }) | std::ranges::to<std::vector>();
    const auto push = checked(gpu.texture(MTLSizeMake(cells, cells, 1U), MTLPixelFormatR32Float, MTLTextureUsageShaderRead, std::as_bytes(std::span{drop}), {.volume = true}));
    constexpr auto frame = 1.0 / 60.0;
    simulation_wave_scene scene{.speed = 1.0F, .damping = 0.0F, .absorption = 0.1F, .forcing = push};
    const World world{*this, {.frame = frame, .history = 0U}};
    const auto waves =
        made<simulation_waves, simulation_waves_destroy>([&](auto value, auto error) { return simulation_waves_create(world.held.get(), &pond, 1.0F / float{cells}, &scene, value, error); });
    const auto steepness_at = [&](int reached) {
        world.reach(reached * frame);
        const auto shown = world.frame();
        field_picture slope{};
        done([&](void** error) { return simulation_waves_field_read(waves.get(), shown.get(), simulation_wave_quantity_slope, &slope, error); });
        return std::ranges::fold_left(read((__bridge id<MTLTexture>)slope.picture.texture), 0.0, [](double held, const auto& surface) static {
            return held + std::pow(static_cast<double>(surface[1]), 2.0) + std::pow(static_cast<double>(surface[2]), 2.0);
        });
    };
    const auto thrown = steepness_at(4);
    scene.forcing = nil;
    done([&](void** error) { return simulation_waves_edit(waves.get(), &scene, error); });
    const auto left = steepness_at(94);
    REQUIRE(thrown > 0.0);
    CHECK((left / thrown < 0.01) == (side == simulation_side_open));
}

TEST_CASE_METHOD(Library, "a surface starts from the heights it is given at any size, and again where an edit gives others", "[native][gpu][simulation]") {
    constexpr auto cells = 32UZ;
    const simulation_domain pond{.size = {.x = 1.0F, .y = 1.0F, .z = 1.0F / float{cells}}, .lower = {}, .upper = {}};
    const auto level = [&](float height, std::size_t side) {
        const std::vector<float> heights(side * side, height);
        return checked(gpu.texture(MTLSizeMake(side, side, 1U), MTLPixelFormatR32Float, MTLTextureUsageShaderRead, std::as_bytes(std::span{heights}), {.volume = true}));
    };
    const auto low = level(0.25F, cells);
    const auto high = level(0.5F, 3U);
    simulation_wave_scene scene{.speed = 1.0F, .raised = low};
    const World world{*this, {.frame = 1.0 / 60.0, .history = 1ULL << 26U}};
    const auto waves =
        made<simulation_waves, simulation_waves_destroy>([&](auto value, auto error) { return simulation_waves_create(world.held.get(), &pond, 1.0F / float{cells}, &scene, value, error); });
    const auto height_at = [&](double time) {
        world.reach(time);
        const auto shown = world.frame();
        field_picture slope{};
        done([&](void** error) { return simulation_waves_field_read(waves.get(), shown.get(), simulation_wave_quantity_slope, &slope, error); });
        return read((__bridge id<MTLTexture>)slope.picture.texture)[cells * cells / 2U][0];
    };
    CHECK(height_at(0.0) == 0.25F);
    CHECK(height_at(0.5) == 0.25F);
    scene.raised = high;
    done([&](void** error) { return simulation_waves_edit(waves.get(), &scene, error); });
    scene.raised = nil;
    done([&](void** error) { return simulation_waves_edit(waves.get(), &scene, error); });
    CHECK(height_at(1.0) == 0.5F);
    CHECK(height_at(0.25) == 0.25F);
    CHECK(height_at(1.0) == 0.5F);
}

}
