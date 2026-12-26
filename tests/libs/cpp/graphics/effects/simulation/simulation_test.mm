#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <numeric>
#include <ranges>
#include <span>
#include <string>
#include <tuple>
#include <utility>
#include <vector>

#include "graphics/effects/simulation/simulation.h"
#include "metal/compute_harness.hpp"

namespace {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;
using test::metal::checked;
using test::metal::default_device;
using test::metal::supporting;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto kelvin_lift = 9.81F / 293.0F;
constexpr combustion_fuel gas{
    .heat = 5e7F,
    .heat_capacity = 1200.0F,
    .oxygen = 4.0F,
    .ignition = 700.0F,
    .activation = 9000.0F,
    .rate = 200.0F,
    .soot_yield = 0.0F,
    .soot_growth = 0.0F,
    .soot_burning = 0.0F,
    .gas_absorption = 0.0F
};
constexpr simulation_air air{.temperature = 293.0F, .density = 1.2F, .oxygen = 0.232F};

// --- [FIXTURES] ------------------------------------------------------------------------

template <typename Element>
auto elements(id<MTLBuffer> buffer [[clang::lifetimebound]]) -> std::span<const Element> {
    REQUIRE(buffer.storageMode == MTLStorageModeShared);
#pragma clang unsafe_buffer_usage begin
    return {static_cast<const Element*>(buffer.contents), buffer.length / sizeof(Element)};
#pragma clang unsafe_buffer_usage end
}

auto done(auto call) -> void {
    const simulation_error* error = nullptr;
    const auto status = call(&error);
    const std::string message = simulation_error_message_read(error);
    simulation_error_destroy(error);
    INFO(message);
    REQUIRE(status == simulation_status_done);
}

struct Library {
    id<MTLDevice> device = checked(
        default_device().and_then([](id<MTLDevice> found) { return supporting(found, "Metal 4 command queues", [found supportsFamily:MTLGPUFamilyMetal4]).transform([found] { return found; }); }));
    std::unique_ptr<simulation_library, std::constant_wrapper<simulation_library_destroy>> held = [this] {
        simulation_library* opened = nullptr;
        const simulation_shaders shaders{.path = SIMULATION_SHADERS, .bytes = nullptr, .size = 0U};
        done([&](const simulation_error** error) {
            return simulation_library_open(simulation_library_interface_digest(), (__bridge void*)device, &scheduling_pace_shared, &shaders, 1U, &opened, error);
        });
        return decltype(held){opened};
    }();

    auto shared(NSUInteger length) const -> id<MTLBuffer> {
        return checked(test::metal::present([device newBufferWithLength:length options:MTLResourceStorageModeShared], test::metal::Compute_failure::buffer, "shared bytes"));
    }

    auto read(id<MTLTexture> source) const -> std::vector<std::array<float, 4>> {
        const MTLSize size{.width = source.width, .height = source.height, .depth = source.depth};
        const auto lanes = source.pixelFormat == MTLPixelFormatRGBA16Float ? 4UZ : source.pixelFormat == MTLPixelFormatRG16Float ? 2UZ : 0UZ;
        REQUIRE(lanes > 0U);
        const auto row = size.width * lanes * sizeof(_Float16);
        const auto buffer = shared(row * size.height * size.depth);
        const id<MTLCommandBuffer> commands = [[device newCommandQueue] commandBuffer];
        const id<MTLBlitCommandEncoder> encoder = [commands blitCommandEncoder];
        [encoder copyFromTexture:source
                         sourceSlice:0U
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
        const auto stored = elements<_Float16>(buffer);
        return std::views::indices(size.width * size.height * size.depth) | std::views::transform([&](std::size_t cell) {
            const auto lane = [&](std::size_t at) { return at < lanes ? static_cast<float>(stored[cell * lanes + at]) : 0.0F; };
            return std::array{lane(0U), lane(1U), lane(2U), lane(3U)};
        }) | std::ranges::to<std::vector>();
    }
};

struct Fluid {
    std::reference_wrapper<const Library> library;
    std::unique_ptr<simulation_fluid, std::constant_wrapper<simulation_fluid_destroy>> held;

    Fluid(const Library& owner, const simulation_domain& domain, const simulation_resolution& resolution, const simulation_scene& scene)
        : library{owner} {
        simulation_fluid* made = nullptr;
        done([&](const simulation_error** error) { return simulation_fluid_create(owner.held.get(), &domain, &resolution, &scene, &made, error); });
        held.reset(made);
    }

    auto at(double time, simulation_field field) const -> std::vector<std::array<float, 4>> {
        done([&](const simulation_error** error) { return simulation_fluid_advance(held.get(), time, error); });
        return library.get().read((__bridge id<MTLTexture>)simulation_fluid_field_read(held.get(), field));
    }
};

auto ball(packed_float3 center, float radius) -> simulation_shape {
    simulation_shape shape{};
    shape.kind = simulation_shape_kind_solid;
    shape.radius = radius;
    shape.center = center;
    shape.extent = {.x = radius, .y = radius, .z = radius};
    return shape;
}

// --- [FLUIDS] --------------------------------------------------------------------------

struct Plume {
    static constexpr auto cells = 32UZ;
    static constexpr auto side = 0.64F;
    static constexpr auto cell = side / float{cells};
    static constexpr packed_float3 burner{.x = 0.32F, .y = 0.08F, .z = 0.32F};
    static constexpr packed_float3 body{.x = 0.32F, .y = 0.4F, .z = 0.32F};

    std::array<fluid_source, 1> sources{};
    std::array<fluid_obstacle, 1> bodies{};
    simulation_domain domain{
        .size = {.x = side, .y = side, .z = side},
        .lower = {simulation_side_open, simulation_side_closed, simulation_side_open},
        .upper = {simulation_side_open, simulation_side_open, simulation_side_open}
    };
    simulation_resolution resolution{.cell = cell, .refinement = 1U, .frame = 1.0F / 60.0F, .courant = 2.0F, .steps = 8U, .cycles = 4U, .solver = simulation_solver_automatic, .history = 1ULL << 30U};
    simulation_scene scene{};

    Plume(simulation_solver solver, bool blocked) {
        sources[0].shape = ball(burner, 0.06F);
        sources[0].quantity = {300.0F, 0.0F, 1e-3F, 0.0F};
        sources[0].rate = 50.0F;
        sources[0].active = {0.0F, 100.0F};
        bodies[0].shape = ball(body, 0.09F);
        bodies[0].velocity = {.x = 0.3F, .y = 0.0F, .z = 0.0F};
        resolution.solver = solver;
        scene.fluid.lift = {kelvin_lift, 0.0F, 0.0F, 0.0F};
        scene.fluid.up = {.x = 0.0F, .y = 1.0F, .z = 0.0F};
        scene.fluid.density = air.density;
        scene.fluid.sharpness = 1.0F;
        scene.air = air;
        scene.sources = sources.data();
        scene.source_count = sources.size();
        scene.obstacles = bodies.data();
        scene.obstacle_count = blocked ? bodies.size() : 0U;
    }

    static auto near(std::array<std::size_t, 3> at, packed_float3 center, float radius) -> bool {
        const std::array offset{(float(at[0]) + 0.5F) * cell - center.x, (float(at[1]) + 0.5F) * cell - center.y, (float(at[2]) + 0.5F) * cell - center.z};
        return std::hypot(offset[0], offset[1], offset[2]) < radius;
    }
};

TEST_CASE_METHOD(Library, "a projected flow carries as much into every free cell as out of it", "[simulation]") {
    const auto [solver, blocked] = GENERATE(table<simulation_solver, bool>({{simulation_solver_transform, false}, {simulation_solver_multigrid, false}, {simulation_solver_automatic, true}}));
    const Plume plume{solver, blocked};
    const auto velocity = Fluid{*this, plume.domain, plume.resolution, plume.scene}.at(0.4, simulation_field_velocity);
    const auto flow = [&](std::array<std::size_t, 3> at, std::size_t axis) { return velocity[at[0] + Plume::cells * (at[1] + Plume::cells * at[2])][axis]; };
    const auto fastest = std::ranges::max(velocity | std::views::transform([](const auto& held) static { return std::max({std::abs(held[0]), std::abs(held[1]), std::abs(held[2])}); }));
    const auto cells = std::views::indices(Plume::cells * Plume::cells * Plume::cells)
                       | std::views::transform([](std::size_t cell) static { return std::array{cell % Plume::cells, cell / Plume::cells % Plume::cells, cell / (Plume::cells * Plume::cells)}; });
    const auto inner = [](const std::array<std::size_t, 3>& at) static { return std::ranges::all_of(at, [](std::size_t place) static { return place > 0U && place + 1U < Plume::cells; }); };
    const auto worst = std::ranges::max(cells | std::views::filter(inner) | std::views::transform([&](const std::array<std::size_t, 3>& at) {
        const auto [x, y, z] = at;
        const auto gained = flow({x + 1U, y, z}, 0U) - flow(at, 0U) + flow({x, y + 1U, z}, 1U) - flow(at, 1U) + flow({x, y, z + 1U}, 2U) - flow(at, 2U);
        return blocked && Plume::near(at, Plume::body, 0.09F + 2.0F * Plume::cell) ? 0.0F : std::abs(gained);
    }));
    REQUIRE(fastest > 0.2F);
    CHECK_THAT(worst / fastest, WithinAbs(0.0, 0.02));
}

TEST_CASE_METHOD(Library, "an earlier time replays the same matter it showed at first", "[simulation]") {
    const Plume plume{simulation_solver_automatic, GENERATE(false, true)};
    const Fluid fluid{*this, plume.domain, plume.resolution, plume.scene};
    const auto first = fluid.at(0.2, simulation_field_quantity);
    const auto later = fluid.at(0.4, simulation_field_quantity);
    CHECK(later != first);
    CHECK(fluid.at(0.2, simulation_field_quantity) == first);
    CHECK(fluid.at(0.4, simulation_field_quantity) == later);
}

TEST_CASE_METHOD(Library, "a sealed box of mixed fuel burns to the heat it holds", "[simulation]") {
    constexpr auto preheat = 800.0F;
    constexpr auto share = 0.05F;
    fluid_source filled{};
    filled.shape = {.kind = simulation_shape_kind_solid, .center = {.x = 0.1F, .y = 0.1F, .z = 0.1F}, .extent = {.x = 1.0F, .y = 1.0F, .z = 1.0F}};
    filled.quantity = {preheat, share, 0.0F, 0.0F};
    filled.rate = 1e4F;
    filled.active = {0.0F, 1.0F / 120.0F};
    simulation_scene scene{};
    scene.fluid.up = {.x = 0.0F, .y = 1.0F, .z = 0.0F};
    scene.fluid.density = air.density;
    scene.air = air;
    scene.sources = &filled;
    scene.source_count = 1U;
    scene.fuel = &gas;
    const simulation_domain sealed{.size = {.x = 0.2F, .y = 0.2F, .z = 0.2F}, .lower = {}, .upper = {}};
    const simulation_resolution resolution{.cell = 0.025F, .refinement = 1U, .frame = 1.0F / 60.0F, .courant = 2.0F, .steps = 1U, .cycles = 1U, .solver = simulation_solver_transform};
    const auto burned = Fluid{*this, sealed, resolution, scene}.at(0.5, simulation_field_quantity);
    const auto [coolest, hottest] = std::ranges::minmax(burned | std::views::transform([](const auto& held) static { return held[0]; }));
    CHECK_THAT(hottest, WithinRel(preheat + gas.heat / gas.heat_capacity * share, 0.02F));
    CHECK_THAT(coolest, WithinRel(hottest, 0.02F));
}

// --- [WAVES] ---------------------------------------------------------------------------

TEST_CASE_METHOD(Library, "ripples leave through open sides and stay between closed ones", "[simulation]") {
    const auto side = GENERATE(simulation_side_open, simulation_side_closed);
    constexpr auto cells = 64UZ;
    const simulation_domain pond{.size = {.x = 1.0F, .y = 1.0F, .z = 1.0F / float{cells}}, .lower = {side, side, simulation_side_closed}, .upper = {side, side, simulation_side_closed}};
    simulation_waves* made = nullptr;
    done([&](const simulation_error** error) { return simulation_waves_create(held.get(), &pond, 1.0F / float{cells}, &made, error); });
    const std::unique_ptr<simulation_waves, std::constant_wrapper<simulation_waves_destroy>> waves{made};
    MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor new];
    descriptor.textureType = MTLTextureType3D;
    descriptor.pixelFormat = MTLPixelFormatR32Float;
    descriptor.width = cells;
    descriptor.height = cells;
    const id<MTLTexture> push = [device newTextureWithDescriptor:descriptor];
    const auto drop = std::views::indices(cells * cells) | std::views::transform([](std::size_t cell) static {
        const auto x = (float(cell % cells) + 0.5F) / float{cells} - 0.5F;
        const auto row = cell / cells;
        const auto y = (float(row) + 0.5F) / float{cells} - 0.5F;
        return 200.0F * std::exp(-(x * x + y * y) / 0.004F);
    }) | std::ranges::to<std::vector>();
    [push replaceRegion:MTLRegionMake3D(0U, 0U, 0U, cells, cells, 1U) mipmapLevel:0U slice:0U withBytes:drop.data() bytesPerRow:cells * sizeof(float) bytesPerImage:std::span{drop}.size_bytes()];
    const auto steepness_after = [&](std::size_t frames, bool pushed) {
        const wave_step step{.domain = pond, .speed = 1.0F, .damping = 0.0F, .shore = 0.1F, .interval = 1.0F / 60.0F};
        std::ranges::for_each(std::views::indices(frames), [&](std::size_t) {
            done([&](const simulation_error** error) { return simulation_waves_advance(waves.get(), &step, pushed ? (__bridge void*)push : nullptr, nullptr, nullptr, 0U, error); });
        });
        return std::ranges::fold_left(read((__bridge id<MTLTexture>)simulation_waves_surface_read(waves.get())), 0.0, [](double held, const auto& surface) static {
            return held + std::pow(static_cast<double>(surface[1]), 2.0) + std::pow(static_cast<double>(surface[2]), 2.0);
        });
    };
    const auto thrown = steepness_after(4U, true);
    const auto left = steepness_after(90U, false);
    REQUIRE(thrown > 0.0);
    CHECK((left / thrown < 0.01) == (side == simulation_side_open));
}

// --- [PARTICLES] -----------------------------------------------------------------------

TEST_CASE_METHOD(Library, "sand falls at the speed its drag balances", "[simulation]") {
    constexpr auto grains = 256U;
    constexpr particle_step step{
        .domain = {.size = {.x = 2.0F, .y = 20.0F, .z = 2.0F}, .lower = {}, .upper = {}},
        .material = {.density = 2650.0F, .heat_capacity = 800.0F, .emissivity = 0.0F, .bounce = 0.0F, .grip = 0.0F},
        .birth = {.life = 100.0F, .life_spread = 0.0F, .diameter = 2e-4F, .diameter_spread = 0.0F, .temperature = 293.0F, .scatter = 0.0F},
        .gravity = {.x = 0.0F, .y = -9.81F, .z = 0.0F},
        .wind = {},
        .air_density = 1.2F,
        .air_viscosity = 1.81e-5F,
        .air_temperature = 293.0F,
        .time = 0.0F,
        .interval = 0.01F,
        .seed = 4U,
    };
    const auto balance = std::ranges::fold_left(std::views::indices(64), 1.0F, [&](float speed, int) {
        const auto reynolds = step.air_density * speed * step.birth.diameter / step.air_viscosity;
        const auto free = (step.material.density) * step.birth.diameter * step.birth.diameter * 9.81F / (18.0F * step.air_viscosity);
        return std::midpoint(speed, free / (1.0F + 0.15F * std::pow(reynolds, 0.687F)));
    });
    fluid_source hopper{};
    hopper.shape = ball({.x = 1.0F, .y = 19.0F, .z = 1.0F}, 0.2F);
    simulation_particles* made = nullptr;
    done([&](const simulation_error** error) { return simulation_particles_create(held.get(), grains, &made, error); });
    const std::unique_ptr<simulation_particles, std::constant_wrapper<simulation_particles_destroy>> particles{made};
    std::ranges::for_each(std::views::indices(200U), [&](std::uint32_t at) {
        particle_step placed = step;
        placed.time = float(at) * step.interval;
        done([&](const simulation_error** error) { return simulation_particles_advance(particles.get(), &placed, &hopper, at == 0U ? float{grains} : 0.0F, nullptr, error); });
    });
    REQUIRE(simulation_particles_count_read(particles.get()) == grains);
    const auto falling = elements<particle>((__bridge id<MTLBuffer>)simulation_particles_buffer_read(particles.get()));
    CHECK_THAT(-falling.front().velocity.y, WithinRel(balance, 0.03F));
}

// --- [PICTURE] -------------------------------------------------------------------------

TEST_CASE_METHOD(Library, "a grain sends as much light through a pixel, a disc or a streak as its size gives", "[simulation]") {
    constexpr auto side = 64UZ;
    const auto lit = [&](float diameter, float speed) {
        const particle_step step{
            .domain = {.size = {.x = 10.0F, .y = 10.0F, .z = 10.0F}, .lower = {}, .upper = {}},
            .material = {.density = 1000.0F, .heat_capacity = 1000.0F, .emissivity = 0.0F, .bounce = 0.0F, .grip = 0.0F},
            .birth = {.life = 100.0F, .life_spread = 0.0F, .diameter = diameter, .diameter_spread = 0.0F, .temperature = 1500.0F, .scatter = 0.0F},
            .interval = 0.1F,
            .seed = 1U,
        };
        fluid_source spark{};
        spark.shape = ball({.x = 5.0F, .y = 5.0F, .z = 5.0F}, 0.01F);
        spark.velocity = {.x = speed, .y = 0.0F, .z = 0.0F};
        simulation_particles* made = nullptr;
        done([&](const simulation_error** error) { return simulation_particles_create(held.get(), 1U, &made, error); });
        const std::unique_ptr<simulation_particles, std::constant_wrapper<simulation_particles_destroy>> grain{made};
        std::ranges::for_each(
            std::array{1.0F, 0.0F}, [&](float births) { done([&](const simulation_error** error) { return simulation_particles_advance(grain.get(), &step, &spark, births, nullptr, error); }); });
        REQUIRE(simulation_particles_count_read(grain.get()) == 1U);
        MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:side height:side mipmapped:NO];
        descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        descriptor.storageMode = MTLStorageModeShared;
        const id<MTLTexture> target = [device newTextureWithDescriptor:descriptor];
        simulation_drawing drawing{};
        drawing.layer.view.camera.view_to_world = {{{1.0F, 0.0F, 0.0F, 0.0F}, {0.0F, 1.0F, 0.0F, 0.0F}, {0.0F, 0.0F, 1.0F, 0.0F}, {5.0F, 5.0F, 9.0F, 1.0F}}};
        drawing.layer.view.camera.lens.kind = metal_projection_code_rectilinear;
        drawing.layer.view.camera.lens.width = side;
        drawing.layer.view.camera.lens.height = side;
        drawing.layer.view.camera.lens.size = {1.0F, 1.0F};
        drawing.layer.medium.hottest = 3000.0F;
        drawing.layer.march.samples = 1U;
        drawing.grains.emissivity = 1.0F;
        drawing.grains.shutter = step.interval;
        drawing.light_cells = 1U;
        drawing.particles = grain.get();
        drawing.target = (__bridge void*)target;
        done([&](const simulation_error** error) { return simulation_draw(held.get(), &drawing, error); });
        std::vector<std::array<float, 4>> pixels(side * side);
        [target getBytes:pixels.data() bytesPerRow:side * sizeof(pixels.front()) fromRegion:MTLRegionMake2D(0U, 0U, side, side) mipmapLevel:0U];
        return std::ranges::fold_left(pixels, 0.0, [](double sum, const auto& pixel) static { return sum + static_cast<double>(pixel[0]); }) / std::pow(static_cast<double>(diameter), 2.0);
    };
    const auto small = lit(0.02F, 0.0F);
    REQUIRE(small > 0.0);
    CHECK_THAT(lit(0.5F, 0.0F), WithinRel(small, 0.05));
    CHECK_THAT(lit(0.02F, 10.0F), WithinRel(small, 0.05));
    CHECK_THAT(lit(0.2F, 10.0F), WithinRel(small, 0.05));
}

// --- [POTENTIAL] -----------------------------------------------------------------------

struct Pictures : Library {

    static constexpr auto width = 131UZ;
    static constexpr auto height = 97UZ;

    static auto drawn(auto value) -> std::vector<float> {
        return std::views::indices(width * height) | std::views::transform([&](std::size_t at) {
            const auto row = at / width;
            return value(static_cast<float>(at % width) + 0.5F, static_cast<float>(row) + 0.5F);
        }) | std::ranges::to<std::vector>();
    }

    auto stored(const std::vector<float>& picture) const -> id<MTLTexture> {
        MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:width height:height mipmapped:NO];
        descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        descriptor.storageMode = MTLStorageModeShared;
        const id<MTLTexture> made = [device newTextureWithDescriptor:descriptor];
        [made replaceRegion:MTLRegionMake2D(0U, 0U, width, height) mipmapLevel:0U withBytes:picture.data() bytesPerRow:width * sizeof(float)];
        return made;
    }

    auto solved(simulation_potential potential) const -> std::vector<float> {
        std::vector<float> picture(width * height);
        const id<MTLTexture> result = stored(picture);
        potential.problem.pitch = 1.0F;
        potential.problem.channels = 1U;
        potential.cycles = 12U;
        potential.result = (__bridge void*)result;
        done([&](const simulation_error** error) { return simulation_potential_solve(held.get(), &potential, error); });
        [result getBytes:picture.data() bytesPerRow:width * sizeof(float) fromRegion:MTLRegionMake2D(0U, 0U, width, height) mipmapLevel:0U];
        return picture;
    }

    static auto farthest(const std::vector<float>& found, const std::vector<float>& expected) -> float {
        return std::ranges::max(std::views::zip_transform([](float one, float other) static { return std::abs(one - other); }, found, expected));
    }
};

TEST_CASE_METHOD(Pictures, "a dome over a disc is the paraboloid of its curvature", "[simulation]") {
    constexpr auto radius = 40.0F;
    const auto beyond = [](float x, float y) static { return std::hypot(x - 65.5F, y - 48.5F); };
    const auto mask = stored(drawn([&](float x, float y) { return std::clamp(0.5F + radius - beyond(x, y), 0.0F, 1.0F); }));
    const auto dome = solved({.problem = {.load = {-4.0F / (radius * radius), 0.0F, 0.0F, 0.0F}}, .mask = (__bridge void*)mask});
    CHECK(farthest(dome, drawn([&](float x, float y) { return std::max(1.0F - std::pow(beyond(x, y) / radius, 2.0F), 0.0F); })) < 0.03F);
}

TEST_CASE_METHOD(Pictures, "a hole filled from another picture keeps its changes and meets the rim", "[simulation]") {
    const auto detail = [](float x, float y) static { return std::sin(0.4F * x) * std::cos(0.3F * y); };
    const auto ramp = [](float x, float y) static { return 3.0F + 0.02F * x - 0.01F * y; };
    const auto guide = stored(drawn(detail));
    const auto expected = drawn([&](float x, float y) { return detail(x, y) + ramp(x, y); });
    const auto inside = [](float x, float y) static { return std::abs(x - 70.0F) < 25.0F && std::abs(y - 50.0F) < 30.0F; };
    const auto rim = stored(drawn([&](float x, float y) { return inside(x, y) ? 0.0F : detail(x, y) + ramp(x, y); }));
    const auto mask = stored(drawn([&](float x, float y) { return inside(x, y) ? 1.0F : 0.0F; }));
    const auto filled = solved({.guide = (__bridge void*)guide, .mask = (__bridge void*)mask, .held = (__bridge void*)rim});
    CHECK(farthest(filled, expected) < 0.01F);
}

// --- [NEIGHBORS] -----------------------------------------------------------------------

TEST_CASE_METHOD(Library, "every point stands once in the span of its own cell", "[simulation]") {
    const auto [deep, count] = GENERATE(table<std::uint32_t, std::uint32_t>({{1U, 1U}, {1U, 3000U}, {7U, 3000U}}));
    const neighbor_grid grid{.lower = {}, .reach = 0.1F, .cells = {9U, 5U, deep}, .stride = 3U};
    const auto draw = [](std::uint32_t at) { return std::fmod(float(at) * 0.754877666F, 1.0F); };
    const auto points =
        std::views::indices(3U * count) | std::views::transform([&](std::uint32_t at) { return draw(at + 1U) * grid.reach * float(grid.cells[at % 3U]); }) | std::ranges::to<std::vector>();
    const auto placed = checked(
        test::metal::present([device newBufferWithBytes:points.data() length:std::span{points}.size_bytes() options:MTLResourceStorageModeShared], test::metal::Compute_failure::buffer, "points"));
    const auto offsets = shared(simulation_neighbors_size_read(&grid));
    const auto ordered = shared(count * sizeof(std::uint32_t));
    done([&](const simulation_error** error) { return simulation_neighbors_index(held.get(), (__bridge void*)placed, count, &grid, (__bridge void*)offsets, (__bridge void*)ordered, error); });
    const auto cell_of = [&](std::uint32_t point) {
        const auto axis = [&](std::uint32_t at) { return static_cast<std::uint32_t>(points[3U * point + at] / grid.reach); };
        return std::array{axis(0U), axis(1U), axis(2U)};
    };
    const auto starts = elements<std::uint32_t>(offsets);
    const auto order = elements<std::uint32_t>(ordered);
    auto spans = starts | std::views::adjacent<2> | std::views::filter([&](const auto& span) { return std::get<0>(span) < std::get<1>(span) && std::get<1>(span) <= count; });
    CHECK(std::ranges::all_of(spans, [&](const auto& span) {
        const auto held_points = order.subspan(std::get<0>(span), std::get<1>(span) - std::get<0>(span));
        return std::ranges::all_of(held_points, [&](std::uint32_t point) { return cell_of(point) == cell_of(held_points.front()); });
    }));
    auto sorted = order | std::ranges::to<std::vector>();
    std::ranges::sort(sorted);
    CHECK(std::ranges::equal(sorted, std::views::indices(count)));
}

}
