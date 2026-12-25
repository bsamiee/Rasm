#include <cmath>

#include "graphics/effects/simulation/simulation.hpp"

// --- [TYPES] ---------------------------------------------------------------------------

struct simulation_waves {
    simulation_library& library;
    simulation_domain domain;
    graphics::simulation::Swapped state;
    id<MTLTexture> surface;
    id<MTLTexture> faces;
    id<MTLTexture> walls;
    bool blank{true};
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto simulation_waves_create(simulation_library* library, const simulation_domain* domain, float cell, simulation_waves** waves, const simulation_error** error) noexcept -> simulation_status {
    using namespace graphics;
    return simulation::reported(error, [&] {
        const auto cells = simulation::resolved(*domain, cell);
        const std::pair state{MTLPixelFormatRG32Float, cells};
        const std::pair carried{MTLPixelFormatRGBA16Float, cells};
        return simulation::volumes(library->machine->device(), std::array{state, state, carried, carried, carried}).transform([&](const auto& made) {
            *waves = new simulation_waves{*library, *domain, {made[0], made[1]}, made[2], made[3], made[4]};
        });
    });
}

auto simulation_waves_advance(simulation_waves* waves,
    void* metal4_queue,
    const wave_step* step,
    void* _Nullable forcing,
    void* _Nullable depth,
    const fluid_obstacle* _Nullable obstacles,
    size_t obstacle_count,
    const simulation_error** error) noexcept -> simulation_status {
    using namespace graphics;
    return simulation::reported(error, [&] {
        constexpr auto stable = 0.8;
        auto& [library, domain, state, surface, faces, walls, blank] = *waves;
        scheduling::Schedule schedule{*library.machine, simulation::borrowed<id<MTL4CommandQueue>>(metal4_queue), library.pace};
        const auto cells = simulation::extent(surface);
        const auto steepness = std::ranges::fold_left(std::views::indices(3UZ), 0.0, [&](double held, std::size_t axis) {
            const auto count = static_cast<double>(simulation::along(cells, axis));
            return held + (count > 1.0 ? std::pow(count / static_cast<double>(simulation::dimensions(domain)[axis]), 2.0) : 0.0);
        });
        const auto steps = static_cast<std::uint32_t>(std::max(std::ceil(static_cast<double>(step->interval) * step->speed * std::sqrt(steepness) / stable), 1.0));
        wave_step divided = *step;
        divided.domain = domain;
        divided.interval /= static_cast<float>(steps);
        const auto bodies = simulation::shapes(library.machine->device(), std::span{obstacles, obstacle_count});
        const id<MTLTexture> _Nullable open = bodies.count > 0U ? faces : nil;
        const auto run = [&](const char* kernel, std::vector<id<MTLTexture> _Nullable> textures) {
            return schedule.run(scheduling::Pass{.kernel = {kernel}, .grid = cells, .textures = std::move(textures), .arguments = {{0U, scheduling::bytes(divided)}}});
        };
        fluid_step placed{};
        placed.domain = domain;
        placed.obstacles = bodies.count;
        return (std::exchange(blank, false) ? run("simulation_clear", {state.now}) : scheduling::Outcome<>{})
            .and_then([&] {
                return bodies.count > 0U ? schedule.run(scheduling::Pass{
                                               .kernel = {"fluid_boundaries"},
                                               .grid = cells,
                                               .textures = {faces, walls},
                                               .arguments = {{0U, scheduling::bytes(placed)}, {1U, scheduling::Range{bodies.records}}},
                                               .reached = bodies.fields,
                                           })
                                         : scheduling::Outcome<>{};
            })
            .and_then([&] {
                return scheduling::each(std::views::indices(steps), [&](std::uint32_t) {
                    return run("wave_equation", {state.next, state.now, open, simulation::borrowed<id<MTLTexture>>(forcing), simulation::borrowed<id<MTLTexture>>(depth)}).transform([&] { std::swap(state.now, state.next); });
                });
            })
            .and_then([&] { return run("wave_slopes", {surface, state.now, open}); })
            .and_then([&] { return schedule.finish(); });
    });
}

auto simulation_waves_surface_read(const simulation_waves* waves) noexcept -> void* { return (__bridge void*)waves->surface; }

auto simulation_waves_state_read(const simulation_waves* waves) noexcept -> void* { return (__bridge void*)waves->state.now; }

auto simulation_waves_destroy(simulation_waves* _Nullable waves) noexcept -> void { delete waves; }
