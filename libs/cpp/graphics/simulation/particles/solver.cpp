#include "solver.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <iterator>
#include <limits>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "forces.h"
#include "graphics/scheduling/ordering.h"
#include "graphics/scheduling/ordering.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/fields/chain.h"
#include "graphics/shading/fields/lowering.h"
#include "graphics/shading/fields/pictures.h"
#include "sources.h"
#include "state.h"

namespace graphics::simulation {

namespace {

using scheduling::buffer;
using scheduling::counting;
using scheduling::counts;
using scheduling::grouped;
using scheduling::Handle;
using scheduling::Plan;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [TYPES] ---------------------------------------------------------------------------

struct Kind {
    std::uint32_t type;
    std::size_t bytes;
};

struct Rows {
    std::vector<std::byte> bytes{};
    std::vector<field_picture_slot> pictures{};
};

struct Lowered {
    Rows rows{};
    simulation_particle_frame frame{};
    std::vector<simulation_particle_batch> batches{};
    std::vector<simulation_particle_shape_source> sources{};
};

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array force_kinds{
#define FORCE_KIND(name) Kind{.type = simulation_particle_force_##name, .bytes = sizeof(simulation_particle_##name)},
    SIMULATION_PARTICLE_FORCES(FORCE_KIND)
#undef FORCE_KIND
};

constexpr std::array source_kinds{
#define SOURCE_KIND(name) Kind{.type = simulation_particle_origin_##name, .bytes = sizeof(simulation_particle_##name##_source)},
    SIMULATION_PARTICLE_SOURCES(SOURCE_KIND)
#undef SOURCE_KIND
};

constexpr field_type reading{
    .name = "simulation_particle_reading",
    .size = sizeof(simulation_particle_reading),
    .derived = 0U,
    .members = nullptr,
    .member_count = 0U,
    .constant = nullptr,
    .moving = nullptr,
    .reach = nullptr,
    .made = nullptr
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ROWS]

auto refused(const char* control, std::size_t row, double value) -> std::unexpected<scheduling_refusal> {
    return std::unexpected{scheduling_refusal{.control = control, .value = value, .least = 0.0, .most = 0.0, .row = static_cast<std::uint32_t>(row) + 1U}};
}

auto graph_of(const simulation_particle_design& design, const field_node& entry, const simulation_particle_step& step) -> field_graph {
    return {
        .fields = design.fields,
        .field_count = design.field_count,
        .controls = entry.controls,
        .control_count = entry.control_count,
        .added = &reading,
        .added_count = 1U,
        .extent = {design.domain.size.x, design.domain.size.y},
        .time = static_cast<float>(step.time),
        .shutter = static_cast<float>(step.interval)
    };
}

auto appended(Rows& rows, const simulation_particle_design& design, const simulation_particle_step& step, const field_node& entry, std::span<const Kind> kinds, const char* control, std::size_t index)
    -> std::expected<std::uint32_t, scheduling_refusal> {
    const auto kind = std::ranges::find(kinds, entry.type, &Kind::type);
    const auto lower = [&] -> std::expected<std::uint32_t, scheduling_refusal> {
        const auto first = rows.bytes.size();
        constexpr auto head = sizeof(simulation_particle_row) + std::size_t{simulation_particle_record_bytes};
        const auto graph = graph_of(design, entry, step);
        const field_storage none{};
        const auto measured = field_graph_lower(&graph, &none);
        const auto stride = head + measured.bytes;
        rows.bytes.resize(first + stride);
        const auto place = std::span{rows.bytes}.subspan(first);
        const auto record = place.subspan(sizeof(simulation_particle_row));
#pragma clang unsafe_buffer_usage begin
        std::ranges::copy(std::span{static_cast<const std::byte*>(entry.record), kind->bytes}, record.begin());
#pragma clang unsafe_buffer_usage end
        std::vector<field_picture_slot> pictures(measured.pictures);
        const field_storage storage{
            .record = record.data(),
            .lists = nullptr,
            .list_count = 0U,
            .bytes = place.subspan(head).data(),
            .capacity = measured.bytes,
            .pictures = pictures.data(),
            .picture_capacity = pictures.size()
        };
        const auto done = field_graph_lower(&graph, &storage);
        const simulation_particle_row row{
            .stride = static_cast<std::uint32_t>(stride),
            .type = entry.type,
            .chain = done.bytes > 0U ? static_cast<std::uint32_t>(head) : 0U,
            .pictures = static_cast<std::uint32_t>(rows.pictures.size())
        };
        std::ranges::copy(std::as_bytes(std::span{&row, 1UZ}), place.begin());
        rows.pictures.append_range(pictures);
        return done.refusal == field_refusal_none ? std::expected<std::uint32_t, scheduling_refusal>{static_cast<std::uint32_t>(first)} : refused(control, index, done.field);
    };
    return kind != kinds.end() ? lower() : refused(control, index, entry.type);
}

// --- [BIRTHS]

auto batches_of(const simulation_particle_emission& emission, std::uint32_t source, double time, double interval) -> std::vector<simulation_particle_batch> {
    const auto end = double{emission.start} + double{emission.length};
    const auto pulsed = emission.on > 0.0F && emission.off > 0.0F;
    const auto period = double{emission.on} + double{emission.off};
    const auto rate = double{emission.rate};
    const auto most = emission.most > 0U ? static_cast<double>(emission.most) : std::numeric_limits<double>::infinity();
    const auto given = [&](double elapsed) { return std::max(std::ceil((rate * elapsed) - 0.5), 0.0); };
    const auto each = pulsed ? static_cast<double>(emission.burst) + given(emission.on) : 0.0;
    const auto pulse_at = [&](double moment) { return pulsed ? std::max(std::floor((moment - double{emission.start}) / period), 0.0) : 0.0; };
    const auto batch = [&](double rank, double count, double first, double spacing) {
        return simulation_particle_batch{
            .source = source,
            .count = static_cast<std::uint32_t>(std::clamp(most - rank, 0.0, count)),
            .rank = static_cast<std::uint32_t>(static_cast<std::uint64_t>(rank)),
            .first = static_cast<float>(first - time),
            .spacing = static_cast<float>(spacing)
        };
    };
    const auto pulses = std::views::iota(static_cast<std::uint64_t>(pulse_at(time)), static_cast<std::uint64_t>(pulse_at(time + interval)) + 1U);
    return pulses
           | std::views::transform([&](std::uint64_t pulse) {
                 const auto opening = double{emission.start} + (static_cast<double>(pulse) * period * (pulsed ? 1.0 : 0.0));
                 const auto closing = std::min(end, pulsed ? opening + double{emission.on} : end);
                 const auto rank = static_cast<double>(pulse) * each;
                 const auto bursts = opening >= time && opening < time + interval && opening < end ? static_cast<double>(emission.burst) : 0.0;
                 const auto from = given(std::clamp(time, opening, std::max(closing, opening)) - opening);
                 const auto until = given(std::clamp(time + interval, opening, std::max(closing, opening)) - opening);
                 return std::array{
                     batch(rank, bursts, opening, 0.0),
                     batch(rank + static_cast<double>(emission.burst) + from,
                         until - from,
                         opening + ((from + 0.5) / std::max(rate, std::numeric_limits<double>::min())),
                         1.0 / std::max(rate, std::numeric_limits<double>::min()))
                 };
             })
           | std::views::join
           | std::views::filter([](const simulation_particle_batch& made) static { return made.count > 0U; })
           | std::ranges::to<std::vector>();
}

// --- [LOWERING]

auto lowered(const simulation_particle_step& step) -> std::expected<Lowered, scheduling_refusal> {
    const auto& design = *step.design;
    const auto forces = scheduling::listed(design.forces, design.force_count);
    const auto sources = scheduling::listed(design.sources, design.source_count);
    const std::expected<Lowered, scheduling_refusal> blank{Lowered{
        .frame = {
            .domain = design.domain,
            .medium = design.medium,
            .seconds = static_cast<std::uint32_t>(std::floor(step.time)),
            .time = static_cast<float>(step.time - std::floor(step.time)),
            .interval = static_cast<float>(step.interval),
            .capacity = design.capacity,
            .overflow = design.overflow,
            .forces = static_cast<std::uint32_t>(forces.size()),
            .batches = 0U,
            .seed = design.seed,
            .flat = design.flat,
            .sources = {}
        }
    }};
    const auto forced = std::ranges::fold_left(std::views::enumerate(forces), blank, [&](std::expected<Lowered, scheduling_refusal> held, const auto& entry) {
        const auto& [index, force] = entry;
        return held.and_then([&](Lowered& kept) -> std::expected<Lowered, scheduling_refusal> {
            return appended(kept.rows, design, step, force, force_kinds, "forces", static_cast<std::size_t>(index)).transform([&](std::uint32_t) { return std::move(kept); });
        });
    });
    return std::ranges::fold_left(std::views::enumerate(sources), forced, [&](std::expected<Lowered, scheduling_refusal> held, const auto& entry) {
        const auto& [index, source] = entry;
        return held.and_then([&](Lowered& kept) -> std::expected<Lowered, scheduling_refusal> {
            const auto number = static_cast<std::size_t>(index);
            return appended(kept.rows, design, step, source, source_kinds, "sources", number).transform([&](std::uint32_t first) {
                simulation_particle_shape_source shaped{};
                std::ranges::copy(std::span{kept.rows.bytes}.subspan(first + sizeof(simulation_particle_row), sizeof(shaped)), std::as_writable_bytes(std::span{&shaped, 1UZ}).begin());
                std::span{kept.frame.sources}[number] = first;
                kept.batches.append_range(batches_of(shaped.emission, static_cast<std::uint32_t>(number), step.time, step.interval));
                kept.frame.batches = static_cast<std::uint32_t>(kept.batches.size());
                kept.sources.push_back(shaped);
                return std::move(kept);
            });
        });
    });
}

// --- [PASSES]

auto weighed(Plan& plan, const Lowered& design) -> Resource {
    const auto cells = static_cast<std::uint32_t>(design.sources.size()) * std::uint32_t{simulation_source_cells};
    const auto made = [&](Plan& apart) {
        const auto weights = apart.result(simulation_particles_role_weights, counts(cells));
        std::ranges::for_each(std::views::enumerate(design.sources), [&](const auto& entry) {
            const auto& [index, source] = entry;
            const simulation_source_table table{.first = static_cast<std::uint32_t>(index) * std::uint32_t{simulation_source_cells}, .whole = std::numeric_limits<std::uint32_t>::max() / cells};
            const simulation_particle_shape_source outline{.shape = source.shape};
            apart.update({.function = "simulation_source_weights", .grid = {simulation_source_cells, 1U, 1U}}, weights, {.records = {Record{table}, Record{outline}}});
        });
        return scheduling::summed(apart, weights, cells);
    };
    return cells > 0U ? plan.prepared(simulation_particles_role_weights, counts(cells), made) : Resource::none;
}

auto planned(const simulation_particle_step& step, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& design = *step.design;
    return within("capacity", design.capacity, 1.0, 0x1p26)
        .and_then([&] { return within("sources", static_cast<double>(design.source_count), 0.0, simulation_particle_source_limit); })
        .and_then([&] { return within("forces", static_cast<double>(design.force_count), 0.0, simulation_particle_row_limit); })
        .and_then([&] { return lowered(step); })
        .and_then([&](Lowered made) {
            return within("sources", static_cast<double>(made.batches.size()), 0.0, simulation_particle_batch_limit)
                .and_then([&] { return within("fields", static_cast<double>(made.rows.pictures.size()), 0.0, simulation_particles_picture_limit); })
                .transform([&] { return std::move(made); });
        })
        .transform([&](const Lowered& made) {
            Plan plan{request, simulation_particles_role_store};
            const auto particles = buffer(std::uint64_t{design.capacity} * sizeof(simulation_particle));
            const auto places = counts(design.capacity);
            const auto store = buffer(sizeof(simulation_particle_store));
            const auto field = [&](simulation_particles_role role) { return plan.supplied(role, {.kind = scheduling_resource_kind_volume}); };
            const auto held = plan.supplied(simulation_particles_role_before, particles);
            const auto held_order = plan.supplied(simulation_particles_role_order_before, places);
            const auto held_store = plan.supplied(simulation_particles_role_store_before, store);
            const std::array air{field(simulation_particles_role_velocity), field(simulation_particles_role_faces), field(simulation_particles_role_walls)};
            const std::vector<std::byte> blank(made.rows.pictures.size() * sizeof(std::uint64_t));
            const std::vector settings{Record{made.rows.bytes}, Record{blank}, Record{made.frame}};
            const auto handles = std::views::enumerate(made.rows.pictures) | std::views::transform([&](const auto& entry) {
                const auto index = static_cast<std::uint32_t>(std::get<0>(entry));
                return Handle{.record = 1U, .offset = std::size_t{index} * sizeof(std::uint64_t), .texture = plan.supplied(simulation_particles_role_pictures + index, {})};
            }) | std::ranges::to<std::vector>();
            const auto reads = [&](std::vector<Resource> buffers, Resource count) {
                buffers.append_range(air);
                buffers.push_back(count);
                return scheduling::Reads{.resources = std::move(buffers), .records = settings, .handles = handles};
            };
            const std::vector timed{Record{made.frame}, Record{made.batches}};
            const scheduling_pass alone{.grid = {1U, 1U, 1U}};
            const auto once = [&](const char* function) {
                auto pass = alone;
                pass.function = function;
                return pass;
            };

            const auto next = plan.result(simulation_particles_role_particles, particles);
            const auto order = plan.result(simulation_particles_role_order, places);
            const auto next_store = plan.result(simulation_particles_role_store, store);
            const auto call = plan.run(once("simulation_particles_call"), buffer(sizeof(simulation_particle_call)), {.resources = {held_store}, .records = timed});
            const auto alive = plan.scratch(counts(design.capacity));
            plan.update(grouped(plan, design.capacity, scheduling_group_threads, held_store).over({.function = "simulation_particles_step"}),
                std::array{next, alive},
                reads({held, held_order, call}, held_store),
                scheduling_access_written);
            const auto sums = scheduling::summed(plan, alive, design.capacity, held_store);
            scheduling::kept(plan, sums, design.capacity, held_store, order);
            const auto births = plan.scratch(buffer(sizeof(simulation_particle_births)));
            plan.update(once("simulation_particles_admit"), std::array{births, next_store}, {.resources = {held_store, sums, call}, .records = timed}, scheduling_access_written);
            plan.update(grouped(plan, design.capacity, scheduling_group_threads, births).over({.function = "simulation_particles_bear"}),
                std::array{next, order},
                reads({births, sums, weighed(plan, made)}, births));
            return plan;
        });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto simulation_particles_plan(const simulation_particle_step* step, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::simulation::planned(*step, *request); }, storage, size, refusal);
}
