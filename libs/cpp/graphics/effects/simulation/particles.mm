#include "graphics/effects/simulation/fluids.hpp"

// --- [TYPES] ---------------------------------------------------------------------------

struct simulation_particles {
    simulation_library& library;
    std::uint32_t capacity;
    id<MTLBuffer> grains;
    id<MTLBuffer> alive;
    id<MTLBuffer> count;
    std::uint32_t first{};
    float owed{};
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto simulation_particles_create(simulation_library* library, uint32_t capacity, simulation_particles** particles, const simulation_error** error) noexcept -> simulation_status {
    using namespace graphics;
    return simulation::reported(error, [&]() -> scheduling::Outcome<> {
        const auto buffer = [&](std::size_t size) { return [library->machine->device() newBufferWithLength:size options:MTLResourceStorageModeShared]; };
        const auto make = [&]() -> scheduling::Outcome<> {
            *particles = new simulation_particles{*library, capacity, buffer(capacity * sizeof(particle)), buffer(capacity * sizeof(std::uint32_t)), buffer(sizeof(std::uint32_t))};
            return {};
        };
        return capacity > 0U ? make() : scheduling::failure(scheduling::Cause::invalid, "a particle store needs room for one particle");
    });
}

auto simulation_particles_advance(simulation_particles* particles,
    void* metal4_queue,
    const particle_step* step,
    const fluid_source* source,
    float births,
    const simulation_fluid* _Nullable air,
    const simulation_error** error) noexcept -> simulation_status {
    using namespace graphics;
    return simulation::reported(error, [&] {
        auto& [library, capacity, grains, alive, count, first, owed] = *particles;
        scheduling::Schedule schedule{*library.machine, simulation::borrowed<id<MTL4CommandQueue>>(metal4_queue), library.pace};
        const auto due = owed + births;
        const auto born = static_cast<std::uint32_t>(std::min(due, static_cast<float>(capacity)));
        particle_step placed = *step;
        placed.capacity = capacity;
        placed.first = std::exchange(first, (first + born) % capacity);
        placed.born = born;
        owed = due - std::floor(due);
        const auto shape = simulation::shapes(library.machine->device(), std::span{source, 1UZ});
        const auto flow = air != nullptr ? std::vector<id<MTLTexture> _Nullable>{air->velocity.now, air->open(0U)} : std::vector<id<MTLTexture> _Nullable>{nil, nil};
        return schedule.fill(scheduling::Range{count})
            .and_then([&] {
                return schedule.run(scheduling::Pass{
                    .kernel = {"particle_motion"},
                    .grid = {capacity, 1U, 1U},
                    .textures = flow,
                    .arguments = {{0U, scheduling::Range{grains}}, {1U, scheduling::bytes(placed)}, {2U, scheduling::Range{shape.records}}, {3U, scheduling::Range{alive}}, {4U, scheduling::Range{count}}},
                    .reached = shape.fields,
                });
            })
            .and_then([&] { return schedule.finish(); });
    });
}

auto simulation_particles_buffer_read(const simulation_particles* particles) noexcept -> void* { return (__bridge void*)particles->grains; }

auto simulation_particles_alive_read(const simulation_particles* particles) noexcept -> void* { return (__bridge void*)particles->alive; }

auto simulation_particles_count_read(const simulation_particles* particles) noexcept -> uint32_t { return *static_cast<const std::uint32_t*>(particles->count.contents); }

auto simulation_particles_destroy(simulation_particles* _Nullable particles) noexcept -> void { delete particles; }
