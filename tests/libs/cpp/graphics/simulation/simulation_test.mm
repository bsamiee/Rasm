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
#include <functional>
#include <memory>
#include <numeric>
#include <ranges>
#include <span>
#include <string>
#include <tuple>
#include <utility>
#include <vector>

#include "graphics/simulation/fluids/compositing.h"
#include "graphics/simulation/fluids/flow.h"
#include "graphics/simulation/library.h"
#include "graphics/simulation/particles/system.h"
#include "graphics/simulation/potentials/gradients.h"
#include "graphics/simulation/waves.h"
#include "metal/compute_harness.hpp"

namespace {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;
using test::metal::checked;

// --- [VALUES] --------------------------------------------------------------------------

constexpr simulation_fuel gas{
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
constexpr simulation_air air{.temperature = 293.0F, .density = 1.2F, .oxygen = 0.232F, .expansion = 0.0F};

// --- [FIXTURES] ------------------------------------------------------------------------

auto done(auto call) -> void {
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

    auto read(id<MTLTexture> source) const -> std::vector<std::array<float, 4>> {
        const MTLSize size{.width = source.width, .height = source.height, .depth = source.depth};
        const auto lanes = source.pixelFormat == MTLPixelFormatRGBA16Float ? 4UZ : source.pixelFormat == MTLPixelFormatRG16Float ? 2UZ : 0UZ;
        REQUIRE(lanes > 0U);
        const auto row = size.width * lanes * sizeof(_Float16);
        const auto buffer = checked(gpu.buffer(row * size.height * size.depth));
        const id<MTLCommandBuffer> commands = [[gpu.device() newCommandQueue] commandBuffer];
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
        const auto stored = test::metal::buffer_span<const _Float16>(buffer);
        return std::views::indices(size.width * size.height * size.depth) | std::views::transform([&](std::size_t cell) {
            const auto lane = [&](std::size_t at) { return at < lanes ? static_cast<float>(stored[cell * lanes + at]) : 0.0F; };
            return std::array{lane(0U), lane(1U), lane(2U), lane(3U)};
        }) | std::ranges::to<std::vector>();
    }
};

struct Fluid {
    std::reference_wrapper<const Library> library;
    std::unique_ptr<simulation_fluid, std::constant_wrapper<simulation_fluid_destroy>> held;

    Fluid(const Library& owner, const simulation_domain& domain, const simulation_resolution& resolution, const simulation_fluid_scene& scene)
        : library{owner},
          held{made<simulation_fluid, simulation_fluid_destroy>([&](auto value, auto error) { return simulation_fluid_create(owner.held.get(), &domain, &resolution, &scene, value, error); })} {}

    auto advance(double time) const -> void {
        done([&](void** error) { return simulation_fluid_advance(held.get(), time, scheduling_pace_shared, error); });
    }

    auto edit(const simulation_fluid_scene& scene) const -> void {
        done([&](void** error) { return simulation_fluid_edit(held.get(), &scene, error); });
    }

    auto volume(simulation_quantity quantity) const -> field_volume {
        field_volume volume{};
        done([&](void** error) { return simulation_fluid_field_read(held.get(), quantity, &volume, error); });
        return volume;
    }

    auto stored(simulation_quantity quantity) const -> std::vector<std::array<float, 4>> { return library.get().read((__bridge id<MTLTexture>)volume(quantity).volume.texture); }

    auto values(simulation_quantity quantity) const -> std::vector<float> {
        const auto held_volume = volume(quantity);
        return stored(quantity) | std::views::transform([&](const auto& lanes) { return held_volume.offset + held_volume.scale * lanes[held_volume.first]; }) | std::ranges::to<std::vector>();
    }

    auto at(double time, simulation_quantity quantity) const -> std::vector<std::array<float, 4>> {
        advance(time);
        return stored(quantity);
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

    std::array<simulation_fluid_source, 1> sources{};
    std::array<simulation_body, 1> bodies{};
    simulation_domain domain{
        .size = {.x = side, .y = side, .z = side},
        .lower = {simulation_side_open, simulation_side_closed, simulation_side_open},
        .upper = {simulation_side_open, simulation_side_open, simulation_side_open}
    };
    simulation_resolution resolution{.cell = cell, .refinement = 1U, .frame = 1.0F / 60.0F, .courant = 2.0F, .steps = 8U, .cycles = 4U, .solver = simulation_solver_automatic, .history = 1ULL << 30U};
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
        scene.sources = sources.data();
        scene.source_count = sources.size();
        scene.bodies = bodies.data();
        scene.body_count = blocked ? bodies.size() : 0U;
    }

    static auto near(std::array<std::size_t, 3> at, packed_float3 center, float radius) -> bool {
        const std::array offset{(float(at[0]) + 0.5F) * cell - center.x, (float(at[1]) + 0.5F) * cell - center.y, (float(at[2]) + 0.5F) * cell - center.z};
        return std::hypot(offset[0], offset[1], offset[2]) < radius;
    }
};

TEST_CASE_METHOD(Library, "a projected flow carries as much into every free cell as out of it", "[simulation]") {
    const auto [solver, blocked] = GENERATE(table<simulation_solver, bool>({{simulation_solver_transform, false}, {simulation_solver_multigrid, false}, {simulation_solver_automatic, true}}));
    const Plume plume{solver, blocked};
    const auto velocity = Fluid{*this, plume.domain, plume.resolution, plume.scene}.at(0.4, simulation_quantity_velocity);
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
    const auto first = fluid.at(0.2, simulation_quantity_smoke);
    const auto later = fluid.at(0.4, simulation_quantity_smoke);
    CHECK(later != first);
    CHECK(fluid.at(0.2, simulation_quantity_smoke) == first);
    CHECK(fluid.at(0.4, simulation_quantity_smoke) == later);
}

TEST_CASE_METHOD(Library, "a sealed box of mixed fuel burns to the heat it holds", "[simulation]") {
    constexpr auto preheat = 800.0F;
    constexpr auto share = 0.05F;
    simulation_fluid_source filled{};
    filled.shape = {.kind = simulation_shape_kind_solid, .center = {.x = 0.1F, .y = 0.1F, .z = 0.1F}, .extent = {.x = 1.0F, .y = 1.0F, .z = 1.0F}};
    filled.matter = {.temperature = air.temperature + preheat, .fuel = share};
    filled.rates = {.temperature = 1e4F, .fuel = 1e4F};
    filled.active = {0.0F, 1.0F / 120.0F};
    simulation_fluid_scene scene{};
    scene.air = air;
    scene.sources = &filled;
    scene.source_count = 1U;
    scene.fuel = &gas;
    const simulation_domain sealed{.size = {.x = 0.2F, .y = 0.2F, .z = 0.2F}, .lower = {}, .upper = {}};
    const simulation_resolution resolution{.cell = 0.025F, .refinement = 1U, .frame = 1.0F / 60.0F, .courant = 2.0F, .steps = 1U, .cycles = 1U, .solver = simulation_solver_transform};
    const Fluid fluid{*this, sealed, resolution, scene};
    fluid.advance(0.5);
    const auto [coolest, hottest] = std::ranges::minmax(fluid.values(simulation_quantity_temperature));
    CHECK_THAT(hottest, WithinRel(air.temperature + preheat + gas.heat / gas.heat_capacity * share, 0.02F));
    CHECK_THAT(coolest, WithinRel(hottest, 0.02F));
}

struct Chamber {
    static constexpr auto frame = 1.0F / 60.0F;
    static constexpr auto forever = 100.0F;

    std::size_t cells;
    float side;
    std::array<simulation_fluid_source, 2> sources{};
    simulation_domain domain;
    simulation_resolution resolution;
    simulation_fluid_scene scene{};

    Chamber(std::size_t count, float cell, simulation_side border, float length)
        : cells{count},
          side{static_cast<float>(count) * cell},
          domain{.size = {.x = side, .y = side, .z = side}, .lower = {border, border, border}, .upper = {border, border, border}},
          resolution{.cell = cell, .refinement = 1U, .frame = length, .courant = 1.0F, .steps = 16U, .cycles = 6U, .solver = simulation_solver_automatic} {
        scene.air = air;
        scene.fluid.sharpness = 1.0F;
        scene.sources = sources.data();
        scene.source_count = sources.size();
    }

    auto middle() const -> packed_float3 { return {.x = 0.5F * side, .y = 0.5F * side, .z = 0.5F * side}; }

    auto whole() const -> simulation_shape { return {.kind = simulation_shape_kind_solid, .center = middle(), .extent = {.x = side, .y = side, .z = side}}; }

    auto central() const -> std::size_t { return cells / 2U * (1U + cells * (1U + cells)); }
};

TEST_CASE_METHOD(Library, "gas heated evenly in the open keeps its heat and thins its smoke by what it grew", "[simulation]") {
    constexpr auto smoke = 1e-3F;
    constexpr auto hot = 1800.0F;
    Chamber chamber{16U, 0.02F, simulation_side_open, Chamber::frame};
    chamber.sources[0].shape = chamber.whole();
    chamber.sources[0].matter = {.smoke = smoke, .color = {1.0F, 1.0F, 1.0F}};
    chamber.sources[0].rates = {.smoke = 1e6F};
    chamber.sources[0].active = {0.0F, 0.1F * Chamber::frame};
    chamber.sources[1].shape = chamber.whole();
    chamber.sources[1].supply = simulation_supply_added;
    chamber.sources[1].matter = {.temperature = hot - air.temperature};
    chamber.sources[1].rates = {.temperature = 1.0F};
    chamber.sources[1].active = {0.0F, 1.0F};
    const Fluid fluid{*this, chamber.domain, chamber.resolution, chamber.scene};
    fluid.advance(1.0);
    CHECK_THAT(fluid.values(simulation_quantity_temperature)[chamber.central()], WithinRel(hot, 0.01F));
    CHECK_THAT(fluid.values(simulation_quantity_smoke)[chamber.central()], WithinRel(smoke * air.temperature / hot, 0.03F));
}

TEST_CASE_METHOD(Library, "a warm ball let go rises as its weight moves it and the air around it", "[simulation]") {
    constexpr auto warm = 600.0F;
    constexpr auto gravity = 9.81F;
    constexpr auto instant = 1e-2F;
    constexpr auto radius = 5.0F;
    Chamber chamber{40U, 0.01F, simulation_side_closed, instant};
    chamber.sources[0].shape = ball(chamber.middle(), radius * chamber.resolution.cell);
    chamber.sources[0].matter = {.temperature = warm};
    chamber.sources[0].rates = {.temperature = 1e6F};
    chamber.sources[0].active = {0.0F, instant};
    const Fluid fluid{*this, chamber.domain, chamber.resolution, chamber.scene};
    fluid.advance(instant);
    chamber.scene.source_count = 0U;
    chamber.scene.fluid.gravity = {.x = 0.0F, .y = -gravity, .z = 0.0F};
    chamber.scene.fluid.buoyancy = 1.0F;
    fluid.edit(chamber.scene);
    fluid.advance(2.0 * static_cast<double>(instant));
    const auto velocity = fluid.stored(simulation_quantity_velocity);
    const auto half = 0.5F * static_cast<float>(chamber.cells);
    const auto rising = std::views::indices(velocity.size()) | std::views::filter([&](std::size_t cell) {
        const std::array place{cell % chamber.cells, cell / chamber.cells % chamber.cells, cell / (chamber.cells * chamber.cells)};
        return std::hypot(static_cast<float>(place[0]) + 0.5F - half, static_cast<float>(place[1]) - half, static_cast<float>(place[2]) + 0.5F - half) < radius - 1.5F;
    }) | std::views::transform([&](std::size_t cell) {
        return velocity[cell][1];
    }) | std::ranges::to<std::vector>();
    const auto lightness = air.temperature / warm;
    const auto expected = gravity * (1.0F - lightness) / (lightness + 0.5F);
    CHECK_THAT(std::ranges::fold_left(rising, 0.0F, std::plus{}) / static_cast<float>(rising.size()) / instant, WithinRel(expected, 0.1F));
}

TEST_CASE_METHOD(Library, "a heater warms the smoke around it and takes none of it away", "[simulation]") {
    Chamber chamber{16U, 0.02F, simulation_side_closed, Chamber::frame};
    chamber.sources[0].shape = chamber.whole();
    chamber.sources[0].matter = {.smoke = 1e-3F, .color = {1.0F, 1.0F, 1.0F}};
    chamber.sources[0].rates = {.smoke = 1e6F};
    chamber.sources[0].active = {0.0F, Chamber::frame};
    chamber.sources[1].shape = ball(chamber.middle(), 0.05F);
    chamber.sources[1].matter = {.temperature = 900.0F};
    chamber.sources[1].rates = {.temperature = 60.0F};
    chamber.sources[1].active = {Chamber::frame, Chamber::forever};
    chamber.scene.fluid.gravity = {.x = 0.0F, .y = -9.81F, .z = 0.0F};
    chamber.scene.fluid.buoyancy = 1.0F;
    const Fluid fluid{*this, chamber.domain, chamber.resolution, chamber.scene};
    const auto mass = [&] { return std::ranges::fold_left(fluid.values(simulation_quantity_smoke), 0.0, std::plus{}); };
    fluid.advance(static_cast<double>(Chamber::frame));
    const auto before = mass();
    fluid.advance(0.25);
    REQUIRE(std::ranges::max(fluid.values(simulation_quantity_temperature)) > 800.0F);
    CHECK_THAT(mass(), WithinRel(before, 0.002));
}

TEST_CASE_METHOD(Library, "a field read before an advance stays whole until it ends", "[simulation]") {
    const Plume plume{simulation_solver_automatic, true};
    const Fluid fluid{*this, plume.domain, plume.resolution, plume.scene};
    fluid.advance(0.2);
    const auto quantity = GENERATE(simulation_quantity_velocity, simulation_quantity_smoke);
    const auto texture = (__bridge id<MTLTexture>)fluid.volume(quantity).volume.texture;
    const auto shown = read(texture);
    fluid.advance(0.2 + static_cast<double>(plume.resolution.frame));
    CHECK(read(texture) == shown);
}

// --- [WAVES] ---------------------------------------------------------------------------

TEST_CASE_METHOD(Library, "ripples leave through open sides and stay between closed ones", "[simulation]") {
    const auto side = GENERATE(simulation_side_open, simulation_side_closed);
    constexpr auto cells = 64UZ;
    const simulation_domain pond{.size = {.x = 1.0F, .y = 1.0F, .z = 1.0F / float{cells}}, .lower = {side, side, simulation_side_closed}, .upper = {side, side, simulation_side_closed}};
    const auto waves = made<simulation_waves, simulation_waves_destroy>([&](auto value, auto error) { return simulation_waves_create(held.get(), &pond, 1.0F / float{cells}, value, error); });
    const auto drop = std::views::indices(cells * cells) | std::views::transform([](std::size_t cell) static {
        const auto x = (float(cell % cells) + 0.5F) / float{cells} - 0.5F;
        const auto row = cell / cells;
        const auto y = (float(row) + 0.5F) / float{cells} - 0.5F;
        return 200.0F * std::exp(-(x * x + y * y) / 0.004F);
    }) | std::ranges::to<std::vector>();
    const auto push = checked(gpu.texture(MTLSizeMake(cells, cells, 1U), MTLPixelFormatR32Float, MTLTextureUsageShaderRead, std::as_bytes(std::span{drop}), {.volume = true}));
    const auto steepness_after = [&](std::size_t frames, bool pushed) {
        const wave_step step{.domain = pond, .speed = 1.0F, .damping = 0.0F, .shore = 0.1F, .interval = 1.0F / 60.0F};
        std::ranges::for_each(std::views::indices(frames),
            [&](std::size_t) { done([&](void** error) { return simulation_waves_advance(waves.get(), &step, pushed ? push : nil, nil, nullptr, 0U, scheduling_pace_shared, error); }); });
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
    simulation_fluid_source hopper{};
    hopper.shape = ball({.x = 1.0F, .y = 19.0F, .z = 1.0F}, 0.2F);
    const auto particles = made<simulation_particles, simulation_particles_destroy>([&](auto value, auto error) { return simulation_particles_create(held.get(), grains, value, error); });
    std::ranges::for_each(std::views::indices(200U), [&](std::uint32_t at) {
        particle_step placed = step;
        placed.time = float(at) * step.interval;
        done([&](void** error) { return simulation_particles_advance(particles.get(), &placed, &hopper, at == 0U ? float{grains} : 0.0F, nullptr, scheduling_pace_shared, error); });
    });
    REQUIRE(simulation_particles_count_read(particles.get()) == grains);
    const auto falling = test::metal::buffer_span<const particle>((__bridge id<MTLBuffer>)simulation_particles_buffer_read(particles.get()));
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
        simulation_fluid_source spark{};
        spark.shape = ball({.x = 5.0F, .y = 5.0F, .z = 5.0F}, 0.01F);
        spark.velocity = {.x = speed, .y = 0.0F, .z = 0.0F};
        const auto grain = made<simulation_particles, simulation_particles_destroy>([&](auto value, auto error) { return simulation_particles_create(held.get(), 1U, value, error); });
        std::ranges::for_each(std::array{1.0F, 0.0F},
            [&](float births) { done([&](void** error) { return simulation_particles_advance(grain.get(), &step, &spark, births, nullptr, scheduling_pace_shared, error); }); });
        REQUIRE(simulation_particles_count_read(grain.get()) == 1U);
        const auto target = texture(side, side, MTLPixelFormatRGBA32Float);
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
        drawing.target = target;
        done([&](void** error) { return simulation_draw(held.get(), &drawing, scheduling_pace_shared, error); });
        const auto pixels = checked(gpu.read_texture<std::array<float, 4>>(target));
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

    auto stored(const std::vector<float>& picture) const -> id<MTLTexture> { return texture(width, height, MTLPixelFormatR32Float, std::as_bytes(std::span{picture})); }

    auto solved(simulation_potential potential) const -> std::vector<float> {
        const auto result = stored(std::vector<float>(width * height));
        potential.problem.pitch = 1.0F;
        potential.problem.channels = 1U;
        potential.cycles = 12U;
        potential.result = result;
        done([&](void** error) { return simulation_potential_solve(held.get(), &potential, scheduling_pace_shared, error); });
        return checked(gpu.read_texture<float>(result));
    }

    static auto farthest(const std::vector<float>& found, const std::vector<float>& expected) -> float {
        return std::ranges::max(std::views::zip_transform([](float one, float other) static { return std::abs(one - other); }, found, expected));
    }
};

TEST_CASE_METHOD(Pictures, "a dome over a disc is the paraboloid of its curvature", "[simulation]") {
    constexpr auto radius = 40.0F;
    const auto beyond = [](float x, float y) static { return std::hypot(x - 65.5F, y - 48.5F); };
    const auto mask = stored(drawn([&](float x, float y) { return std::clamp(0.5F + radius - beyond(x, y), 0.0F, 1.0F); }));
    const auto dome = solved({.problem = {.load = {-4.0F / (radius * radius), 0.0F, 0.0F, 0.0F}}, .mask = mask});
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
    const auto filled = solved({.guide = guide, .mask = mask, .held = rim});
    CHECK(farthest(filled, expected) < 0.01F);
}

}
