#pragma once

#import <Metal/Metal.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>

#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "graphics/simulation/fluids/flow.h"
#include "graphics/simulation/library.h"
#include "graphics/simulation/world.h"
#include "metal/compute_harness.hpp"

namespace test::simulation {

using metal::checked;

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr simulation_fuel gas{
    .heat = 5e7F,
    .heat_capacity = 1200.0F,
    .oxygen = 4.0F,
    .ignition = 700.0F,
    .activation = 9000.0F,
    .rate = 200.0F,
    .soot_yield = 0.0F,
    .soot_growth = 0.0F,
    .soot_burning = 0.0F,
    .gas_absorption = 0.0F,
    .mixing = 0.0F,
    .weight = 0.0F
};
inline constexpr simulation_air air{.temperature = 293.0F, .density = 1.2F, .oxygen = 0.232F, .expansion = 0.0F};

// --- [FIXTURES] ------------------------------------------------------------------------

inline auto done(auto call) -> void {
    void* error = nullptr;
    const scheduling_status status = call(&error);
    NSError* const refusal = (__bridge_transfer NSError*)error;
    INFO([NSString stringWithFormat:@"%@", refusal].UTF8String);
    REQUIRE(status == scheduling_status_done);
}

template <typename Made, auto Destroy>
auto made(auto create) -> std::unique_ptr<Made, std::constant_wrapper<Destroy>> {
    Made* value = nullptr;
    done([&](void** error) { return create(&value, error); });
    return std::unique_ptr<Made, std::constant_wrapper<Destroy>>{value};
}

struct Library {
    test::metal::Compute_harness gpu = checked(test::metal::Compute_harness::open({}));
    id<MTL4CommandQueue> queue = [gpu.device() newMTL4CommandQueue];
    std::unique_ptr<simulation_library, std::constant_wrapper<simulation_library_destroy>> held = made<simulation_library, simulation_library_destroy>([this](auto value, auto error) {
        const scheduling_shaders shaders{.path = SIMULATION_SHADERS, .bytes = nullptr, .size = 0U};
        return simulation_library_open(queue, &shaders, 1U, nullptr, value, error);
    });

    auto texture(NSUInteger width, NSUInteger height, MTLPixelFormat format, std::span<const std::byte> texels = {}) const -> id<MTLTexture> {
        return checked(gpu.texture(MTLSizeMake(width, height, 1U), format, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, texels));
    }

    auto read(id<MTLTexture> source, NSUInteger slice = 0U) const -> std::vector<std::array<float, 4>> {
        const MTLSize size{.width = source.width, .height = source.height, .depth = source.depth};
        const bool whole = source.pixelFormat == MTLPixelFormatRGBA32Float;
        const auto lanes = whole || source.pixelFormat == MTLPixelFormatRGBA16Float ? 4UZ
                           : source.pixelFormat == MTLPixelFormatRG16Float          ? 2UZ
                           : source.pixelFormat == MTLPixelFormatR16Float           ? 1UZ
                                                                                    : 0UZ;
        REQUIRE(lanes > 0U);
        const auto row = size.width * lanes * (whole ? sizeof(float) : sizeof(_Float16));
        const auto buffer = checked(gpu.buffer(row * size.height * size.depth));
        const id<MTLCommandBuffer> commands = [[gpu.device() newCommandQueue] commandBuffer];
        const id<MTLBlitCommandEncoder> encoder = [commands blitCommandEncoder];
        [encoder copyFromTexture:source
                         sourceSlice:slice
                         sourceLevel:0U
                        sourceOrigin:MTLOriginMake(0U, 0U, 0U)
                          sourceSize:size
                            toBuffer:buffer
                   destinationOffset:0U
              destinationBytesPerRow:row
            destinationBytesPerImage:row * size.height];
        [encoder endEncoding];
        [commands commit];
        [commands waitUntilCompleted];
        REQUIRE(commands.error == nil);
        const auto singles = test::metal::buffer_span<const float>(buffer);
        const auto halves = test::metal::buffer_span<const _Float16>(buffer);
        return std::views::indices(size.width * size.height * size.depth) | std::views::transform([&](std::size_t cell) {
            const auto lane = [&](std::size_t at) { return at >= lanes ? 0.0F : whole ? singles[cell * lanes + at] : static_cast<float>(halves[cell * lanes + at]); };
            return std::array{lane(0U), lane(1U), lane(2U), lane(3U)};
        }) | std::ranges::to<std::vector>();
    }
};

struct World {
    std::unique_ptr<simulation_world, std::constant_wrapper<simulation_world_destroy>> held;

    World(const Library& library, const simulation_clock& clock)
        : held{made<simulation_world, simulation_world_destroy>([&](auto value, auto error) { return simulation_world_create(library.held.get(), &clock, value, error); })} {}

    auto advance(double time, const std::uint32_t* cancelled = nullptr) const -> scheduling_status {
        return simulation_world_advance(held.get(), time, scheduling_pace_shared, cancelled, nullptr, nullptr);
    }

    auto reach(double time) const -> void {
        done([&](void** error) { return simulation_world_advance(held.get(), time, scheduling_pace_shared, nullptr, nullptr, error); });
    }

    auto frame() const { return std::unique_ptr<simulation_frame, std::constant_wrapper<simulation_frame_destroy>>{simulation_world_frame_read(held.get())}; }
};

struct Fluid {
    std::reference_wrapper<const Library> library;
    World world;
    std::unique_ptr<simulation_fluid, std::constant_wrapper<simulation_fluid_destroy>> held;

    Fluid(const Library& owner, const simulation_clock& clock, const simulation_domain& domain, const simulation_resolution& resolution, const simulation_fluid_scene& scene)
        : library{owner},
          world{owner, clock},
          held{made<simulation_fluid, simulation_fluid_destroy>([&](auto value, auto error) { return simulation_fluid_create(world.held.get(), &domain, &resolution, &scene, value, error); })} {}

    auto edit(const simulation_fluid_scene& scene) const -> void {
        done([&](void** error) { return simulation_fluid_edit(held.get(), &scene, error); });
    }

    auto volume(const simulation_frame* frame, simulation_quantity quantity) const -> field_picture {
        field_picture volume{};
        done([&](void** error) { return simulation_fluid_field_read(held.get(), frame, quantity, &volume, error); });
        return volume;
    }

    auto stored(const simulation_frame* frame, simulation_quantity quantity) const -> std::vector<std::array<float, 4>> {
        return library.get().read((__bridge id<MTLTexture>)volume(frame, quantity).picture.texture);
    }

    auto stored(simulation_quantity quantity) const -> std::vector<std::array<float, 4>> { return stored(world.frame().get(), quantity); }

    auto values(simulation_quantity quantity) const -> std::vector<float> {
        const auto frame = world.frame();
        const auto read = volume(frame.get(), quantity);
        return stored(frame.get(), quantity) | std::views::transform([&](const auto& lanes) { return read.offset + read.scale * lanes[read.first]; }) | std::ranges::to<std::vector>();
    }

    auto at(double time, simulation_quantity quantity) const -> std::vector<std::array<float, 4>> {
        world.reach(time);
        return stored(quantity);
    }
};

inline auto ball(packed_float3 center, float radius) -> simulation_shape { return {.radius = radius, .center = center, .extent = {.x = radius, .y = radius, .z = radius}}; }

struct Plume {
    static constexpr auto cells = 32UZ;
    static constexpr auto side = 0.64F;
    static constexpr auto cell = side / float{cells};
    static constexpr packed_float3 burner{.x = 0.32F, .y = 0.08F, .z = 0.32F};
    static constexpr packed_float3 body{.x = 0.32F, .y = 0.4F, .z = 0.32F};

    std::array<simulation_fluid_source, 1> sources{};
    std::array<simulation_body, 1> bodies{};
    simulation_clock clock{.frame = 1.0 / 60.0, .history = 1ULL << 30U};
    simulation_domain domain{
        .size = {.x = side, .y = side, .z = side},
        .lower = {simulation_side_open, simulation_side_closed, simulation_side_open},
        .upper = {simulation_side_open, simulation_side_open, simulation_side_open}
    };
    simulation_resolution resolution{.cell = cell, .refinement = 1U, .courant = 2.0F, .steps = 8U, .cycles = 4U, .solver = simulation_solver_automatic};
    simulation_fluid_scene scene{};

    Plume(simulation_solver solver, bool blocked) {
        sources[0].shape = ball(burner, 0.06F);
        sources[0].matter = {.temperature = 593.0F, .smoke = 1e-3F, .color = {1.0F, 1.0F, 1.0F}};
        sources[0].rates = {.temperature = 50.0F, .smoke = 50.0F};
        sources[0].active = {0.0F, 100.0F};
        bodies[0].shape = ball(body, 0.09F);
        bodies[0].velocity = {.x = 0.3F, .y = 0.0F, .z = 0.0F};
        resolution.solver = solver;
        scene.fluid.gravity = {.x = 0.0F, .y = -9.81F, .z = 0.0F};
        scene.fluid.buoyancy = 1.0F;
        scene.fluid.sharpness = 1.0F;
        scene.air = air;
        scene.sources = {.first = sources.data(), .count = static_cast<std::uint32_t>(sources.size())};
        scene.bodies = {.first = bodies.data(), .count = blocked ? static_cast<std::uint32_t>(bodies.size()) : 0U};
    }

    static auto near(std::array<std::size_t, 3> at, packed_float3 center, float radius) -> bool {
        const std::array offset{(float(at[0]) + 0.5F) * cell - center.x, (float(at[1]) + 0.5F) * cell - center.y, (float(at[2]) + 0.5F) * cell - center.z};
        return std::hypot(offset[0], offset[1], offset[2]) < radius;
    }
};

}
