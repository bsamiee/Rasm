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
    std::vector<field_picture_slot> pictures{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto shown(const simulation_particle_drawing& drawing) -> std::expected<Shown, scheduling_refusal> {
    const auto looks = data::outcomes::borrowed(drawing.looks, drawing.look_count);
    const auto& size = drawing.sight.domain.size;
    const field_graph graph{.fields = drawing.fields, .field_count = drawing.field_count, .extent = {size.x, size.y}, .time = static_cast<float>(drawing.time), .shutter = drawing.sight.shutter};
    Shown made{.record = {.sight = drawing.sight, .time = graph.time, .looks = static_cast<std::uint32_t>(looks.size())}};
    const auto listed = [&](const auto& entry) {
        const auto& [index, look] = entry;
        const auto number = static_cast<std::size_t>(index);
        return row_of(made.rows, graph, look, sizeof(simulation_particle_look), "looks", number).transform([&](std::size_t first) {
            std::span{made.record.first}[number] = static_cast<std::uint32_t>(first);
        });
    };
    return within("looks", static_cast<double>(looks.size()), 1.0, simulation_particle_source_limit)
        .and_then([&] { return data::outcomes::each(std::views::enumerate(looks), listed); })
        .transform([&] {
            made.pictures = pictures_in(made.rows);
            return std::move(made);
        });
}

auto planned(const simulation_particle_drawing& drawing, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto drawable = [](Shown made) static {
        return within("fields", static_cast<double>(made.pictures.size()), 0.0, simulation_particles_picture_limit).transform([&] { return std::move(made); });
    };
    return within("capacity", drawing.capacity, 1.0, 0x1p26).and_then([&] { return shown(drawing); }).and_then(drawable).transform([&](Shown&& made) {
        auto&& [rows, record, pictures] = std::move(made);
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
                .records = {Record{rows.bytes}, Record{record}},
                .constants = {scheduling::constant(simulation_constant_followed, rows.follows ? 1U : 0U)},
                .handles = Bound_pictures{plan, simulation_particle_sprites_role_pictures, std::move(pictures)}.handles(rows, 0U)},
            scheduling_access_written);
        return plan;
    });
}

}

SCHEDULING_PLAN(simulation_particle_sprites, simulation_particle_drawing, drawing)

extern "C" auto simulation_particle_sprites_pictures_read(const simulation_particle_drawing* drawing, field_picture_slot* slots, std::size_t count) noexcept -> std::size_t {
    return named([&] { return shown(*drawing).transform([](Shown&& made) static { return std::move(made).pictures; }); }, slots, count);
}

}
