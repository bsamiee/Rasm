#include "system.hpp"

#include <span>
#include <vector>

#include "graphics/simulation/fluids/flow.hpp"

using data::outcomes::each;
using graphics::scheduling::buffer;
using graphics::scheduling::bytes;
using graphics::scheduling::Failure;
using graphics::scheduling::Pass;
using graphics::scheduling::Range;
using graphics::scheduling::reported;
using graphics::scheduling::Schedule;
using graphics::scheduling::viewed;
using graphics::simulation::bounded;
using graphics::simulation::Fluid;
using graphics::simulation::Shapes;
using graphics::simulation::shapes;
using graphics::simulation::valid;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto simulation_particles_create(simulation_library* library, uint32_t capacity, simulation_particles** particles, void** error) noexcept -> scheduling_status {
    return reported(error, [&] {
        const auto stored = [&] {
            const std::array lengths{capacity * sizeof(particle), capacity * sizeof(std::uint32_t), sizeof(std::uint32_t)};
            std::array<id<MTLBuffer>, lengths.size()> made{};
            return each(std::views::indices(lengths.size()), [&](std::size_t at) {
                return buffer(library->device(), lengths[at], MTLResourceStorageModeShared).transform([&](id<MTLBuffer> allocated) { made[at] = allocated; });
            }).transform([&] { return made; });
        };
        return valid({{.holds = capacity > 0U, .reason = "a particle store needs room for one particle"}}).and_then(stored).and_then([&](const auto& buffers) {
            return stored().transform([&](const auto& drafts) {
                *particles = std::make_unique<simulation_particles>(simulation_particles{.library = *library, .capacity = capacity, .buffers = buffers, .drafts = drafts}).release();
            });
        });
    });
}

auto simulation_particles_advance(simulation_particles* particles,
    const particle_step* step,
    const simulation_fluid_source* source,
    float births,
    const simulation_fluid* _Nullable air,
    const simulation_frame* _Nullable frame,
    scheduling_pace pace,
    void** error) noexcept -> scheduling_status {
    return reported(error, [&] {
        auto& [library, capacity, first, buffers, drafts, owed, ready, path] = *particles;
        const auto& [grains, alive, count] = drafts;
        auto placed = *step;
        placed.domain = air != nullptr ? air->held.track->solver().domain() : step->domain;
        const auto flow = [&] {
            constexpr auto pictured = [](const Fluid::State& state) static { return std::vector<id<MTLTexture> _Nullable>{state.velocity, state.enclosure.faces, state.enclosure.walls}; };
            return air != nullptr ? air->held.state(*frame).transform(pictured) : std::expected<std::vector<id<MTLTexture> _Nullable>, Failure>{};
        };
        return valid({
                         bounded(placed.domain),
                         {.holds = births >= 0.0F && std::isfinite(births), .reason = "births are a finite number above or at zero"},
                         {.holds = air == nullptr || frame != nullptr, .reason = "a fluid carries particles at a frame of its world"},
                     })
            .and_then(flow)
            .and_then([&](const std::vector<id<MTLTexture> _Nullable>& carrying) { return shapes(viewed(source, 1U)).transform([&](Shapes fed) { return std::pair{carrying, std::move(fed)}; }); })
            .and_then([&](const auto& given) {
                const auto& [carrying, fed] = given;
                const auto due = owed + static_cast<double>(births);
                const auto born = static_cast<std::uint32_t>(std::min(due, static_cast<double>(capacity)));
                placed.capacity = capacity;
                placed.first = first;
                placed.born = born;
                return library.queue()
                    .submit(
                        [&](Schedule& schedule) {
                            return schedule.fill(Range{.buffer = count}).and_then([&] {
                                return schedule.run(Pass{
                                    .kernel = {.name = "particle_motion"},
                                    .grid = {.width = capacity, .height = 1U, .depth = 1U},
                                    .textures = carrying,
                                    .arguments =
                                        {{.slot = 0U, .value = Range{.buffer = grains}},
                                            {.slot = 1U, .value = bytes(placed)},
                                            {.slot = 2U, .value = fed.records},
                                            {.slot = 3U, .value = Range{.buffer = alive}},
                                            {.slot = 4U, .value = Range{.buffer = count}},
                                            {.slot = 5U, .value = Range{.buffer = buffers[0]}},
                                            {.slot = 6U, .value = bytes(static_cast<std::uint32_t>(ready))}},
                                    .reached = fed.fields
                                });
                            });
                        },
                        {.pace = pace})
                    .transform_error([&](Failure cause) {
                        path = {};
                        return cause;
                    })
                    .transform([&] {
                        const auto lengths = graphics::simulation::dimensions(placed.domain);
                        const auto periods = [&](std::size_t axis) { return std::span{placed.domain.lower}[axis] == simulation_side_periodic ? lengths[axis] : 0.0F; };
                        path = {.period = {.x = periods(0U), .y = periods(1U), .z = periods(2U)}, .interval = ready ? placed.interval : 0.0F};
                        std::ranges::swap(buffers, drafts);
                        first = static_cast<std::uint32_t>((std::uint64_t{first} + born) % capacity);
                        owed = due - std::floor(due);
                        ready = true;
                    });
            });
    });
}

auto simulation_particles_buffer_read(const simulation_particles* particles) noexcept -> void* _Nullable { return particles->ready ? (__bridge void*)particles->buffers[0] : nullptr; }

auto simulation_particles_alive_read(const simulation_particles* particles) noexcept -> void* _Nullable { return particles->ready ? (__bridge void*)particles->buffers[1] : nullptr; }

auto simulation_particles_count_read(const simulation_particles* particles) noexcept -> uint32_t { return particles->ready ? *static_cast<const std::uint32_t*>(particles->buffers[2].contents) : 0U; }

auto simulation_particles_destroy(simulation_particles* _Nullable particles) noexcept -> void { std::default_delete<simulation_particles>{}(particles); }
