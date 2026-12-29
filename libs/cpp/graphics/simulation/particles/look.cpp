#include "look.h"

#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>
#include <span>
#include <utility>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/traversal.hxx"
#include "graphics/effects/particles/sprites.h"
#include "graphics/scheduling/ordering.h"
#include "graphics/scheduling/ordering.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/fields/lowering.h"
#include "graphics/shading/fields/pictures.h"
#include "graphics/simulation/domain.h"
#include "graphics/simulation/fields.hxx"
#include "solver.h"
#include "solver.hxx"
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
    const auto& size = drawing.sight.domain.size;
    const auto listed = [&](Shown held, const auto& entry) {
        const auto& [index, look] = entry;
        const auto number = static_cast<std::size_t>(index);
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
        return row_of(held.rows, graph, look, sizeof(simulation_particle_look), "looks", number).transform([&](std::size_t first) {
            std::span{held.record.first}[number] = static_cast<std::uint32_t>(first);
            return std::move(held);
        });
    };
    return within("looks", static_cast<double>(looks.size()), 1.0, simulation_particle_source_limit).and_then([&] {
        Shown blank{.record = {.sight = drawing.sight, .time = static_cast<float>(drawing.time), .looks = static_cast<std::uint32_t>(looks.size()), .first = {}}};
        return data::outcomes::fold(std::views::enumerate(looks), std::move(blank), listed);
    });
}

auto planned(const simulation_particle_drawing& drawing, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto drawable = [](Shown made) static {
        return within("fields", static_cast<double>(pictures_in(made.rows).size()), 0.0, simulation_particles_picture_limit).transform([&] { return std::move(made); });
    };
    return within("capacity", drawing.capacity, 1.0, 0x1p26).and_then([&] { return shown(drawing); }).and_then(drawable).transform([&](const Shown& made) {
        Plan plan{request, simulation_particle_sprites_role_sprites};
        const auto supplied = [&](simulation_particle_sprites_role role, std::uint64_t bytes) { return plan.supplied(role, buffer(bytes)); };
        const auto store = supplied(simulation_particle_sprites_role_store, sizeof(simulation_particle_store));
        const auto sprites = plan.result(simulation_particle_sprites_role_sprites, buffer(std::uint64_t{drawing.capacity} * sizeof(effect_sprite)));
        plan.update(scheduling::grouped(plan, drawing.capacity, scheduling_group_threads, store).over({.function = "simulation_particle_sprites"}),
            sprites,
            {.resources =
                    {supplied(simulation_particle_sprites_role_particles, std::uint64_t{drawing.capacity} * sizeof(simulation_particle)),
                        supplied(simulation_particle_sprites_role_homes, std::uint64_t{drawing.capacity} * sizeof(simulation_particle_home)),
                        plan.supplied(simulation_particle_sprites_role_order, scheduling::counts(drawing.capacity)),
                        store,
                        plan.supplied(simulation_particle_sprites_role_fluence, {.kind = scheduling_resource_kind_volume})},
                .records = {Record{made.rows.bytes}, Record{made.record}},
                .constants = {scheduling::constant(simulation_constant_followed, made.rows.follows ? 1U : 0U)},
                .handles = Bound_pictures{plan, simulation_particle_sprites_role_pictures, pictures_in(made.rows)}.handles(made.rows, 0U)},
            scheduling_access_written);
        return plan;
    });
}

}

extern "C" auto simulation_particle_sprites_plan(const simulation_particle_drawing* drawing, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return scheduling::stated([&] { return planned(*drawing, *request); }, storage, size, refusal);
}

extern "C" auto simulation_particle_sprites_pictures_read(const simulation_particle_drawing* drawing, field_picture_slot* slots, std::size_t count) noexcept -> std::size_t {
    return named([&] { return shown(*drawing).transform([](const auto& made) static { return pictures_in(made.rows); }); }, slots, count);
}

}
