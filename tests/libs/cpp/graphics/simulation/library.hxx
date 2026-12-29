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
#include <span>
#include <type_traits>
#include <utility>
#include <vector>

#include "graphics/simulation/fluids/flow.h"
#include "graphics/simulation/world.h"
#include "metal/compute.hxx"
#include "metal/compute_harness.hxx"

namespace test::simulation {

// --- [FIXTURES] ------------------------------------------------------------------------

// --- [CALLS]

auto done(auto call, auto&&... stated) -> void {
    void* error = nullptr;
    const scheduling_status status = call(std::forward<decltype(stated)>(stated)..., &error);
    NSError* const refusal = (__bridge_transfer NSError*)error;
    INFO(([NSString stringWithFormat:@"%@", refusal].UTF8String));
    REQUIRE(status == scheduling_status_done);
}

template <typename Made>
auto made(auto create, void (*destroy)(Made*), auto... stated) {
    std::unique_ptr<Made, decltype(destroy)> value{nullptr, destroy};
    done(create, stated..., std::out_ptr(value));
    return value;
}

// --- [WORLDS]

struct Library {
    metal::Compute_harness gpu = metal::checked(metal::Compute_harness::open({}));
    std::unique_ptr<simulation_library, std::constant_wrapper<simulation_library_destroy>> held{};

    Library() {
        const scheduling_shaders shaders{.path = SIMULATION_SHADERS, .bytes = nullptr, .size = 0U};
        const id<MTL4CommandQueue> queue = [gpu.device() newMTL4CommandQueue];
        REQUIRE(queue != nil);
        NSString* const script = metal::pipeline_script(NSProcessInfo.processInfo.environment[@"METAL_PIPELINE_SCRIPTS"]);
        const scheduling_opening opening{.script = script.fileSystemRepresentation};
        done(simulation_library_open, queue, &shaders, 1UZ, &opening, std::out_ptr(held));
    }

    template <std::regular_invocable<NSUInteger, NSUInteger> Texel>
    auto filled(NSUInteger width, NSUInteger height, Texel texel, metal::Texture_layout layout = {}) const -> id<MTLTexture> {
        constexpr auto format = std::same_as<std::invoke_result_t<Texel&, NSUInteger, NSUInteger>, float> ? MTLPixelFormatR32Float : MTLPixelFormatRGBA32Float;
        const auto texels = std::views::indices(width * height) | std::views::transform([&](NSUInteger at) { return std::invoke(texel, at % width, at / width); }) | std::ranges::to<std::vector>();
        return metal::checked(gpu.texture(MTLSizeMake(width, height, 1U), format, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, std::as_bytes(std::span{texels}), layout));
    }

    auto read(id<MTLTexture> source, NSUInteger slice = 0U) const -> std::vector<std::array<float, 4>> {
        struct Layout {
            MTLPixelFormat format;
            std::size_t lanes;
            bool whole;
        };

        constexpr std::array layouts{
            Layout{.format = MTLPixelFormatR16Uint, .lanes = 1UZ, .whole = false},
            Layout{.format = MTLPixelFormatR16Float, .lanes = 1UZ, .whole = false},
            Layout{.format = MTLPixelFormatRG16Float, .lanes = 2UZ, .whole = false},
            Layout{.format = MTLPixelFormatRGBA16Float, .lanes = 4UZ, .whole = false},
            Layout{.format = MTLPixelFormatRG32Float, .lanes = 2UZ, .whole = true},
            Layout{.format = MTLPixelFormatRGBA32Float, .lanes = 4UZ, .whole = true}
        };
        const auto layout = std::ranges::find(layouts, source.pixelFormat, &Layout::format);
        REQUIRE(layout != layouts.end());
        const auto lanes = layout->lanes;
        const MTLSize size{.width = source.width, .height = source.height, .depth = source.depth};
        const auto row = size.width * lanes * (layout->whole ? sizeof(float) : sizeof(_Float16));
        const auto buffer = metal::checked(gpu.buffer(row * size.height * size.depth));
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
        const auto singles = metal::buffer_span<const float>(buffer);
        const auto halves = metal::buffer_span<const _Float16>(buffer);
        const auto counts = metal::buffer_span<const std::uint16_t>(buffer);
        const auto small = [&](std::size_t at) { return layout->format == MTLPixelFormatR16Uint ? static_cast<float>(counts[at]) : static_cast<float>(halves[at]); };
        return std::views::indices(size.width * size.height * size.depth) | std::views::transform([&](std::size_t cell) {
            const auto lane = [&](std::size_t at) { return at >= lanes ? 0.0F : layout->whole ? singles[cell * lanes + at] : small(cell * lanes + at); };
            return std::array{lane(0U), lane(1U), lane(2U), lane(3U)};
        }) | std::ranges::to<std::vector>();
    }
};

struct World {
    std::reference_wrapper<const Library> library;
    std::unique_ptr<simulation_world, void (*)(simulation_world*)> held;

    World(const Library& owner, const simulation_clock& clock)
        : library{owner}, held{made(simulation_world_create, simulation_world_destroy, owner.held.get(), &clock)} {}

    auto reach(double time) const -> void { done(simulation_world_advance, held.get(), time, scheduling_pace_shared, nullptr, nullptr); }

    auto frame() const {
        std::unique_ptr<simulation_frame, std::constant_wrapper<simulation_frame_destroy>> shown{simulation_world_frame_read(held.get())};
        REQUIRE(shown);
        return shown;
    }

    auto stored(auto read, const auto& solver, auto quantity) const -> std::vector<std::array<float, 4>> {
        const auto shown = frame();
        field_picture field{};
        done(read, &solver, shown.get(), quantity, &field);
        return library.get().read((__bridge id<MTLTexture>)field.picture.texture);
    }
};

// --- [FLUIDS]

inline constexpr simulation_fluid_parameters weighty{.gravity = {.x = 0.0F, .y = -9.81F, .z = 0.0F}, .buoyancy = 1.0F, .sharpness = 1.0F};

struct Setting {
    simulation_clock clock{.frame = 1.0 / 60.0, .history = 0U};
    simulation_domain domain{};
    simulation_resolution resolution{.cell = 0.02F, .refinement = 1U, .courant = 2.0F, .steps = 32U, .cycles = 6U, .solver = simulation_solver_automatic};
    simulation_fluid_scene scene{.fluid = {.sharpness = 1.0F}, .air = {.temperature = 293.0F, .density = 1.2F, .oxygen = 0.232F, .expansion = 0.0F}};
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
    std::unique_ptr<simulation_fluid, void (*)(simulation_fluid*)> held;

    Fluid(const Library& library, const Setting& setting)
        : world{library, setting.clock}, held{[&] {
              const auto scene = setting.stated();
              return made(simulation_fluid_create, simulation_fluid_destroy, world.held.get(), &setting.domain, &setting.resolution, &scene);
          }()} {}

    auto edit(const Setting& setting) const -> void {
        const auto scene = setting.stated();
        done(simulation_fluid_edit, held.get(), &scene);
    }

    auto volume(const simulation_frame& shown, simulation_quantity quantity) const -> field_picture {
        field_picture field{};
        done(simulation_fluid_field_read, held.get(), &shown, quantity, &field);
        return field;
    }

    auto stored(simulation_quantity quantity) const -> std::vector<std::array<float, 4>> { return world.stored(simulation_fluid_field_read, *held, quantity); }

    auto at(double time, simulation_quantity quantity) const -> std::vector<std::array<float, 4>> {
        world.reach(time);
        return stored(quantity);
    }

    auto values(simulation_quantity quantity) const -> std::vector<float> {
        const auto field = volume(*world.frame(), quantity);
        return stored(quantity) | std::views::transform([&](const auto& lanes) { return field.offset + field.scale * lanes[field.first]; }) | std::ranges::to<std::vector>();
    }
};

constexpr auto ball(packed_float3 center, float radius) -> simulation_shape { return {.radius = radius, .center = center, .extent = {.x = radius, .y = radius, .z = radius}}; }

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
    setting.bodies.assign(blocked ? 1U : 0U, simulation_body{.shape = ball({.x = 0.32F, .y = 0.4F, .z = 0.32F}, 0.09F), .velocity = {.x = 0.3F, .y = 0.0F, .z = 0.0F}});
    return setting;
}

}
