#include "look.h"

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "graphics/effects/particles/sprites.h"
#include "graphics/scheduling/ordering.h"
#include "graphics/scheduling/ordering.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/fields/lowering.h"
#include "graphics/simulation/followed_rows.hpp"
#include "solver.hpp"
#include "state.h"

namespace graphics::simulation {

namespace {

using scheduling::buffer;
using scheduling::Plan;
using scheduling::Record;
using scheduling::within;

// --- [TYPES] ---------------------------------------------------------------------------

struct Shown {
    Rows rows{};
    simulation_particle_shown record{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto shown(const simulation_particle_drawing& drawing) -> std::expected<Shown, scheduling_refusal> {
    const auto looks = data::outcomes::borrowed(drawing.looks, drawing.look_count);
    const std::expected<Shown, scheduling_refusal> blank{
        Shown{.record = {.sight = drawing.sight, .time = static_cast<float>(drawing.time), .looks = static_cast<std::uint32_t>(looks.size()), .first = {}}}
    };
    return std::ranges::fold_left(std::views::enumerate(looks), blank, [&](std::expected<Shown, scheduling_refusal> held, const auto& entry) {
        const auto& [index, look] = entry;
        const auto number = static_cast<std::size_t>(index);
        return held.and_then([&](Shown& kept) {
            const auto& size = drawing.sight.domain.size;
            const field_graph graph{
                .fields = drawing.fields,
                .field_count = drawing.field_count,
                .controls = look.controls,
                .control_count = look.control_count,
                .added = particle_fields.data(),
                .added_count = particle_fields.size(),
                .extent = {size.x, size.y},
                .time = static_cast<float>(drawing.time),
                .shutter = drawing.sight.shutter
            };
            return row_of(kept.rows, graph, look, sizeof(simulation_particle_look), "looks", number).transform([&](std::size_t first) {
                std::span{kept.record.first}[number] = static_cast<std::uint32_t>(first);
                return std::move(kept);
            });
        });
    });
}

auto planned(const simulation_particle_drawing& drawing, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return within("looks", static_cast<double>(drawing.look_count), 1.0, simulation_particle_source_limit)
        .and_then([&] { return within("capacity", drawing.capacity, 1.0, 0x1p26); })
        .and_then([&] { return shown(drawing); })
        .transform([&](const Shown& made) {
            Plan plan{request, simulation_particle_sprites_role_sprites};
            const auto supplied = [&](simulation_particle_sprites_role role, std::uint64_t bytes) { return plan.supplied(role, buffer(bytes)); };
            const auto store = supplied(simulation_particle_sprites_role_store, sizeof(simulation_particle_store));
            const auto sprites = plan.result(simulation_particle_sprites_role_sprites, buffer(std::uint64_t{drawing.capacity} * sizeof(effect_sprite)));
            plan.update(scheduling::grouped(plan, drawing.capacity, scheduling_group_threads, store).over({.function = "simulation_particle_sprites"}),
                sprites,
                {.resources =
                        {supplied(simulation_particle_sprites_role_particles, std::uint64_t{drawing.capacity} * sizeof(simulation_particle)),
                            plan.supplied(simulation_particle_sprites_role_order, scheduling::counts(drawing.capacity)),
                            store,
                            plan.supplied(simulation_particle_sprites_role_fluence, {.kind = scheduling_resource_kind_volume})},
                    .records = {Record{made.rows.bytes}, Record{made.record}},
                    .handles = handles_of(plan, made.rows, simulation_particle_sprites_role_pictures)},
                scheduling_access_written);
            return plan;
        });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto simulation_particle_sprites_plan(const simulation_particle_drawing* drawing, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::simulation::planned(*drawing, *request); }, storage, size, refusal);
}

extern "C" auto simulation_particle_sprites_pictures_read(const simulation_particle_drawing* drawing, field_picture_slot* slots, std::size_t count) noexcept -> std::size_t {
    return graphics::simulation::named(
        [&] { return graphics::simulation::shown(*drawing).transform([](const auto& made) static { return graphics::simulation::slots_of(made.rows); }); }, slots, count);
}
