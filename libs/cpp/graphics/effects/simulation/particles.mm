#include "graphics/effects/simulation/particles.hpp"

#include "graphics/effects/simulation/fluids.hpp"

using graphics::scheduling::buffer;
using graphics::scheduling::bytes;
using graphics::scheduling::Pass;
using graphics::scheduling::Range;
using graphics::scheduling::target_of;
using graphics::scheduling::viewed;
using graphics::simulation::bounded;
using graphics::simulation::reported;
using graphics::simulation::Shapes;
using graphics::simulation::shapes;
using graphics::simulation::valid;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto simulation_particles_create(simulation_library* library, uint32_t capacity, simulation_particles** particles, const simulation_error** error) noexcept -> simulation_status {
    return reported(target_of(error), [&] {
        const auto stored = [&](std::size_t length) { return buffer(library->device(), length, MTLResourceStorageModeShared); };
        return valid({{.holds = capacity > 0U, .reason = "a particle store needs room for one particle"}})
            .and_then([&] { return stored(capacity * sizeof(particle)); })
            .and_then([&](id<MTLBuffer> grains) {
                return stored(capacity * sizeof(std::uint32_t)).and_then([&](id<MTLBuffer> alive) {
                    return stored(sizeof(std::uint32_t)).transform([&](id<MTLBuffer> count) {
                        *particles = std::make_unique<simulation_particles>(simulation_particles{.library = *library, .capacity = capacity, .buffers = {grains, alive, count}}).release();
                    });
                });
            });
    });
}

auto simulation_particles_advance(
    simulation_particles* particles, const particle_step* step, const fluid_source* source, float births, const simulation_fluid* _Nullable air, const simulation_error** error) noexcept
    -> simulation_status {
    return reported(target_of(error), [&] {
        auto& [library, capacity, first, buffers, owed] = *particles;
        const auto& [grains, alive, count] = buffers;
        auto placed = *step;
        placed.domain = air != nullptr ? air->domain : step->domain;
        return valid({
                         bounded(placed.domain),
                         {.holds = births >= 0.0F && std::isfinite(births), .reason = "births are a finite number above or at zero"},
                         {.holds = air == nullptr || air->scene != nullptr, .reason = "a fluid carries particles after it advanced"},
                     })
            .and_then([&] { return shapes(viewed(source, 1U)); })
            .and_then([&](const Shapes& fed) {
                auto schedule = library.schedule();
                const auto due = owed + static_cast<double>(births);
                const auto born = static_cast<std::uint32_t>(std::min(due, static_cast<double>(capacity)));
                placed.capacity = capacity;
                placed.first = first;
                placed.born = born;
                return schedule.fill(Range{.buffer = count})
                    .and_then([&] {
                        return schedule.run(Pass{
                            .kernel = {.name = "particle_motion"},
                            .grid = {.width = capacity, .height = 1U, .depth = 1U},
                            .textures = {air != nullptr ? air->velocity : nil, air != nullptr ? air->open(0U) : nil},
                            .arguments =
                                {{.slot = 0U, .value = Range{.buffer = grains}},
                                    {.slot = 1U, .value = bytes(placed)},
                                    {.slot = 2U, .value = fed.records},
                                    {.slot = 3U, .value = Range{.buffer = alive}},
                                    {.slot = 4U, .value = Range{.buffer = count}}},
                            .reached = fed.fields
                        });
                    })
                    .and_then([&] { return schedule.finish(); })
                    .transform([&] {
                        first = static_cast<std::uint32_t>((std::uint64_t{first} + born) % capacity);
                        owed = due - std::floor(due);
                    });
            });
    });
}

auto simulation_particles_buffer_read(const simulation_particles* particles) noexcept -> void* { return (__bridge void*)particles->buffers[0]; }

auto simulation_particles_alive_read(const simulation_particles* particles) noexcept -> void* { return (__bridge void*)particles->buffers[1]; }

auto simulation_particles_count_read(const simulation_particles* particles) noexcept -> uint32_t { return *static_cast<const std::uint32_t*>(particles->buffers[2].contents); }

auto simulation_particles_destroy(simulation_particles* _Nullable particles) noexcept -> void { std::default_delete<simulation_particles>{}(particles); }
