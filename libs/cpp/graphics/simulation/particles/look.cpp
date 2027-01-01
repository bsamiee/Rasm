#include "look.h"

#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/traversal.hxx"
#include "graphics/effects/particles/sprites.h"
#include "graphics/scheduling/limits.hxx"
#include "graphics/scheduling/ordering.h"
#include "graphics/scheduling/ordering.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/fields/lowering.h"
#include "graphics/shading/fields/pictures.h"
#include "graphics/simulation/fields.hxx"

#include "solver.h"
#include "solver.hxx"
#include "state.h"

namespace graphics::simulation {

namespace {

using scheduling::buffer;
using scheduling::Plan;
using scheduling::within;

// --- [TYPES] ---------------------------------------------------------------------------

struct Shown {
    Rows rows{};
    simulation_particle_shown record{};
    std::vector<field_picture_slot> pictures{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto shown(const simulation_particle_drawing& drawing) -> std::expected<Shown, scheduling_refusal> {
    const auto looks = data::outcomes::borrowed(drawing.looks, drawing.look_count);
    const auto& size = drawing.sight.domain.size;
    const field_graph graph{.fields = drawing.fields, .field_count = drawing.field_count, .extent = {size.x, size.y}, .time = static_cast<float>(drawing.time), .shutter = drawing.sight.shutter};
    Shown made{.record = {.sight = drawing.sight, .time = graph.time}};
    const auto listed = [&](const auto& entry) {
        const auto& [index, look] = entry;
        const auto number = static_cast<std::size_t>(index);
        return row_of(made.rows, graph, look, sizeof(simulation_particle_look), "looks", number).transform([&](std::size_t first) {
            std::span{made.record.first}[number] = static_cast<std::uint32_t>(first);
        });
    };
    return within("looks", looks.size(), 1U, simulation_particle_source_limit)
        .and_then([&] {
            made.record.looks = static_cast<std::uint32_t>(looks.size());
            return data::outcomes::each(std::views::enumerate(looks), listed);
        })
        .transform([&] {
            made.pictures = pictures_in(made.rows);
            return std::move(made);
        });
}

auto planned(const simulation_particle_drawing& drawing, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto drawable = [](Shown made) static {
        return within("fields", static_cast<double>(made.pictures.size()), 0.0, simulation_particles_picture_limit).transform([&] { return std::move(made); });
    };
    return within("capacity", drawing.capacity, 1U, simulation_particle_capacity_limit).and_then([&] { return shown(drawing); }).and_then(drawable).transform([&](Shown&& made) {
        auto&& [rows, record, pictures] = std::move(made);
        Plan plan{request, simulation_particle_sprites_role_sprites};
        const auto store = plan.supplied(simulation_particle_sprites_role_store, buffer<simulation_particle_store>());
        const auto sprites = plan.result(simulation_particle_sprites_role_sprites, buffer<effect_sprite>(drawing.capacity));
        const auto pass = scheduling::grouped(plan, drawing.capacity, scheduling_group_threads, store).over({.function = "simulation_particle_sprites"});
        std::vector resources{
            plan.supplied(simulation_particle_sprites_role_particles, buffer<simulation_particle>(drawing.capacity)),
            plan.supplied(simulation_particle_sprites_role_homes, buffer<simulation_particle_home>(drawing.capacity)),
            plan.supplied(simulation_particle_sprites_role_order, scheduling::counts(drawing.capacity)),
            store,
            plan.supplied(simulation_particle_sprites_role_fluence, {.kind = scheduling_resource_kind_volume})
        };
        const Bound_pictures bound{plan, simulation_particle_sprites_role_pictures, std::move(pictures)};
        plan.update(pass, sprites, bound.reads(std::move(resources), rows, record), scheduling_access_written);
        return plan;
    });
}

}

SCHEDULING_PLAN(simulation_particle_sprites, simulation_particle_drawing, drawing)

extern "C" auto simulation_particle_sprites_pictures_read(const simulation_particle_drawing* drawing, field_picture_slot* slots, std::size_t count) noexcept -> std::size_t {
    return named([&] { return shown(*drawing).transform([](Shown&& made) static { return std::move(made).pictures; }); }, slots, count);
}

}
