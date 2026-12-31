#pragma once

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <ranges>
#include <utility>
#include <vector>

#include "graphics/simulation/fluids/flow.h"
#include "graphics/simulation/world.h"
#include "metal/bindings.hxx"
#include "metal/buffer.hxx"
#include "metal/compute.hxx"
#include "metal/compute_harness.hxx"
#include "metal/operation.hxx"

namespace test::simulation {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr auto frame_step = 1.0 / 60.0;
inline constexpr simulation_fluid_parameters weighty{.gravity = {.y = -9.81F}, .buoyancy = 1.0F, .sharpness = 1.0F};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto ball(packed_float3 center, float radius) -> simulation_shape { return {.radius = radius, .center = center, .extent = {.x = radius, .y = radius, .z = radius}}; }

auto summed(std::ranges::input_range auto&& values) -> double { return std::ranges::fold_left(std::forward<decltype(values)>(values), 0.0, std::plus{}); }

// --- [FIXTURES] ------------------------------------------------------------------------

// --- [WORLDS]

struct Library {
    metal::Compute_harness gpu = metal::checked(metal::Compute_harness::open({}));
    std::unique_ptr<simulation_library, std::constant_wrapper<simulation_library_destroy>> held{};

    Library() {
        const scheduling_shaders shaders{.path = SIMULATION_SHADERS};
        NS_VALID_UNTIL_END_OF_SCOPE NSString* const script = metal::pipeline_script(NSProcessInfo.processInfo.environment[@"METAL_PIPELINE_SCRIPTS"]);
        const scheduling_opening opening{.script = script.fileSystemRepresentation};
        const auto [status, error] = metal::answered(simulation_library_open, gpu.queue(), &shaders, 1UZ, &opening, std::out_ptr(held));
        INFO(([NSString stringWithFormat:@"%@", error].UTF8String));
        REQUIRE(status == scheduling_status_done);
    }

    template <typename Scalar, std::size_t Channels>
    static auto decoded(id<MTLBuffer> buffer, std::size_t count) -> std::vector<std::array<float, 4>> {
        return metal::buffer_span<const std::array<Scalar, Channels>>(buffer).first(count) | std::views::transform([](const auto& texel) static -> std::array<float, 4> {
            std::array<float, 4> lanes{};
            std::ranges::transform(texel, lanes.begin(), [](Scalar value) static { return static_cast<float>(value); });
            return lanes;
        }) | std::ranges::to<std::vector>();
    }

    auto read(id<MTLTexture> source, NSUInteger slice = 0U) const -> std::vector<std::array<float, 4>> {
        struct Layout {
            MTLPixelFormat format;
            decltype(&decoded<float, 4>) decode;
        };

        constexpr std::array layouts{
            Layout{.format = MTLPixelFormatR16Uint, .decode = decoded<std::uint16_t, 1>},
            Layout{.format = MTLPixelFormatR16Float, .decode = decoded<_Float16, 1>},
            Layout{.format = MTLPixelFormatRG16Float, .decode = decoded<_Float16, 2>},
            Layout{.format = MTLPixelFormatRGBA16Float, .decode = decoded<_Float16, 4>},
            Layout{.format = MTLPixelFormatRG32Float, .decode = decoded<float, 2>},
            Layout{.format = MTLPixelFormatRGBA32Float, .decode = decoded<float, 4>}
        };
        const auto layout = std::ranges::find(layouts, source.pixelFormat, &Layout::format);
        REQUIRE(layout != layouts.end());
        NS_VALID_UNTIL_END_OF_SCOPE const id<MTLBuffer> buffer = metal::checked(gpu.download(source, slice));
        return layout->decode(buffer, source.width * source.height * source.depth);
    }
};

struct World {
    std::reference_wrapper<const Library> library;
    std::unique_ptr<simulation_world, std::constant_wrapper<simulation_world_destroy>> held{};

    explicit World(const Library& owner, const simulation_clock& clock = {.frame = frame_step})
        : library{owner} {
        metal::done(simulation_world_create, owner.held.get(), &clock, std::out_ptr(held));
    }

    template <typename Made, auto Destroy>
    auto create(auto open, auto&&... stated) const -> std::unique_ptr<Made, std::constant_wrapper<Destroy>> {
        std::unique_ptr<Made, std::constant_wrapper<Destroy>> made{};
        metal::done(open, held.get(), std::forward<decltype(stated)>(stated)..., std::out_ptr(made));
        return made;
    }

    auto reach(double time) const -> void { metal::done(simulation_world_advance, held.get(), time, scheduling_pace_shared, nullptr, nullptr); }

    auto frame() const {
        return std::unique_ptr<simulation_frame, std::constant_wrapper<simulation_frame_destroy>>{metal::checked(
            metal::present(simulation_world_frame_read(held.get()), metal::Compute_failure::readback, "simulation frame"))};
    }

    template <typename Output = field_picture>
    static auto read_at(auto read, const auto& solver, const simulation_frame& shown, auto&&... stated) -> Output {
        Output out{};
        metal::done(read, solver.get(), &shown, std::forward<decltype(stated)>(stated)..., &out);
        return out;
    }

    auto at(double time, std::invocable<const simulation_frame&> auto read) const {
        reach(time);
        const auto shown = frame();
        return std::invoke(std::move(read), *shown);
    }

    auto stored(double time, auto read, const auto& solver, auto quantity) const -> std::vector<std::array<float, 4>> {
        return at(time, [&](const simulation_frame& shown) { return library.get().read((__bridge id<MTLTexture>)read_at(read, solver, shown, quantity).picture.texture); });
    }
};

// --- [FLUIDS]

struct Setting {
    simulation_clock clock{.frame = frame_step};
    simulation_domain domain{};
    simulation_resolution resolution{.cell = 0.02F, .refinement = 1U, .courant = 2.0F, .steps = 32U, .cycles = 6U, .solver = simulation_solver_automatic};
    simulation_fluid_scene scene{.fluid = {.sharpness = 1.0F}, .air = {.temperature = 293.0F, .density = 1.2F, .oxygen = 0.232F}};
    std::vector<simulation_fluid_source> sources{};
    std::vector<simulation_body> bodies{};

    static auto cube(std::uint32_t cells, float cell, simulation_side border) -> Setting {
        const auto side = static_cast<float>(cells) * cell;
        Setting cubic{.domain = {.size = {.x = side, .y = side, .z = side}, .lower = {border, border, border}, .upper = {border, border, border}}};
        cubic.resolution.cell = cell;
        return cubic;
    }

    auto whole() const -> simulation_shape {
        const auto& [origin, size, lower, upper] = domain;
        return {.center = {.x = origin.x + 0.5F * size.x, .y = origin.y + 0.5F * size.y, .z = origin.z + 0.5F * size.z}, .extent = size};
    }

    auto stated() const [[clang::lifetimebound]] -> simulation_fluid_scene {
        auto given = scene;
        given.sources = {.first = sources.data(), .count = static_cast<std::uint32_t>(sources.size())};
        given.bodies = {.first = bodies.data(), .count = static_cast<std::uint32_t>(bodies.size())};
        return given;
    }
};

struct Fluid {
    World world;
    std::unique_ptr<simulation_fluid, std::constant_wrapper<simulation_fluid_destroy>> held{};

    Fluid(const Library& library, const Setting& setting)
        : world{library, setting.clock} {
        const auto scene = setting.stated();
        held = world.create<simulation_fluid, simulation_fluid_destroy>(simulation_fluid_create, &setting.domain, &setting.resolution, &scene);
    }

    auto edit(const Setting& setting) const -> void {
        const auto scene = setting.stated();
        metal::done(simulation_fluid_edit, held.get(), &scene);
    }

    auto at(double time, simulation_quantity quantity) const -> std::vector<std::array<float, 4>> { return world.stored(time, simulation_fluid_field_read, held, quantity); }

    auto values(simulation_quantity quantity) const -> std::vector<float> {
        const auto shown = world.frame();
        const auto field = World::read_at(simulation_fluid_field_read, held, *shown, quantity);
        return world.library.get().read((__bridge id<MTLTexture>)field.picture.texture)
               | std::views::transform([&](const auto& lanes) { return field.offset + field.scale * lanes[field.first]; })
               | std::ranges::to<std::vector>();
    }

    auto values(double time, simulation_quantity quantity) const -> std::vector<float> {
        world.reach(time);
        return values(quantity);
    }
};

inline auto given(const simulation_shape& shape, simulation_matter matter, float rate, std::array<float, 2> active, simulation_supply supply = simulation_supply_toward) -> simulation_fluid_source {
    const auto paced = [rate](float value) { return value > 0.0F ? rate : 0.0F; };
    matter.color = {.x = 1.0F, .y = 1.0F, .z = 1.0F};
    return {
        .shape = shape,
        .matter = matter,
        .rates = {.temperature = paced(matter.temperature), .fuel = paced(matter.fuel), .smoke = paced(matter.smoke)},
        .supply = supply,
        .active = {active[0], active[1]}
    };
}

inline auto plume(simulation_solver solver, bool blocked, std::uint32_t cells = 32U) -> Setting {
    auto setting = Setting::cube(cells, 0.64F / static_cast<float>(cells), simulation_side_open);
    setting.clock.history = 1ULL << 30U;
    setting.domain.lower[1] = simulation_side_closed;
    setting.resolution.solver = solver;
    setting.scene.fluid = weighty;
    setting.sources = {given(ball({.x = 0.32F, .y = 0.08F, .z = 0.32F}, 0.06F), {.temperature = 593.0F, .smoke = 1e-3F}, 50.0F, {0.0F, 100.0F})};
    setting.bodies.assign(blocked ? 1U : 0U, simulation_body{.shape = ball({.x = 0.32F, .y = 0.4F, .z = 0.32F}, 0.09F), .velocity = {.x = 0.3F}});
    return setting;
}

}
