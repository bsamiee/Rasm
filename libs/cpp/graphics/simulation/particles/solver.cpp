#include "solver.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <limits>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "forces.h"
#include "graphics/scheduling/ordering.h"
#include "graphics/scheduling/ordering.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/fields/lowering.h"
#include "graphics/simulation/domain.h"
#include "graphics/simulation/followed_rows.h"
#include "graphics/simulation/followed_rows.hpp"
#include "neighbors.h"
#include "sources.h"
#include "state.h"

namespace graphics::simulation {

namespace {

using scheduling::buffer;
using scheduling::counting;
using scheduling::counts;
using scheduling::every;
using scheduling::grouped;
using scheduling::Handle;
using scheduling::Indexed;
using scheduling::least_normal;
using scheduling::pairs;
using scheduling::Plan;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [TYPES] ---------------------------------------------------------------------------

struct Kind {
    std::uint32_t type;
    std::size_t bytes;
};

struct Lowered {
    Rows rows{};
    simulation_particle_frame frame{};
    std::vector<simulation_particle_batch> batches{};
    std::vector<Rows> outlines{};
    bool flocks{};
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

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ROWS]

auto refused(const char* control, std::size_t row, double value) -> std::unexpected<scheduling_refusal> {
    return std::unexpected{scheduling_refusal{.control = control, .value = value, .least = 0.0, .most = 0.0, .row = static_cast<std::uint32_t>(row) + 1U}};
}

auto graph_of(const simulation_particle_step& step, const field_node& entry, std::span<const std::uint32_t> results = {}) -> field_graph {
    const auto& design = *step.design;
    return {
        .fields = design.fields,
        .field_count = design.field_count,
        .controls = entry.controls,
        .control_count = entry.control_count,
        .results = results.data(),
        .result_count = results.size(),
        .added = particle_fields.data(),
        .added_count = particle_fields.size(),
        .extent = {step.domain.size.x, step.domain.size.y},
        .time = static_cast<float>(step.time),
        .shutter = static_cast<float>(step.interval)
    };
}

template <typename Row>
auto stated_at(const Rows& rows, std::size_t first) -> Row {
    Row taken{};
    std::ranges::copy(std::span{rows.bytes}.subspan(first + sizeof(simulation_row), sizeof(taken)), std::as_writable_bytes(std::span{&taken, 1UZ}).begin());
    return taken;
}

auto kind_of(std::span<const Kind> kinds, const field_node& entry, const char* control, std::size_t index) -> std::expected<std::size_t, scheduling_refusal> {
    const auto kind = std::ranges::find(kinds, entry.type, &Kind::type);
    return kind != kinds.end() ? std::expected<std::size_t, scheduling_refusal>{kind->bytes} : refused(control, index, entry.type);
}

// --- [BIRTHS]

auto batches_of(const simulation_particle_emission& emission, std::uint32_t source, double time, double interval) -> std::vector<simulation_particle_batch> {
    const auto end = double{emission.start} + double{emission.length};
    const auto pulsed = emission.on > 0.0F && emission.off > 0.0F;
    const auto period = double{emission.on} + double{emission.off};
    const auto rate = double{emission.rate};
    const auto most = emission.most > 0U ? static_cast<double>(emission.most) : std::numeric_limits<double>::infinity();
    const auto given = [&](double elapsed) { return std::max(std::ceil((rate * elapsed) - 0.5), 0.0); };
    const auto each = pulsed ? static_cast<double>(emission.burst) + given(double{emission.on}) : 0.0;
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

auto company_of(const simulation_domain& domain, float reach, std::uint32_t capacity) -> neighbor_grid {
    const std::array sizes{domain.size.x, domain.size.y, domain.size.z};
    const auto least = std::max(double{reach}, least_normal);
    const auto cells_of = [&](double side) { return sizes | std::views::transform([side](float size) { return std::max(std::ceil(double{size} / side), 1.0); }); };
    const auto fits = [&](double side) { return std::ranges::fold_left(cells_of(side), 1.0, std::multiplies{}) <= capacity; };
    const auto widened = std::views::iota(0) | std::views::transform([least](int doublings) { return std::ldexp(least, doublings); });
    const auto side = *std::ranges::find_if(widened, fits);
    neighbor_grid grid{.lower = domain.origin, .reach = static_cast<float>(side), .cells = {}, .stride = sizeof(simulation_particle) / sizeof(float)};
    std::ranges::transform(cells_of(side), std::begin(grid.cells), [](double count) static { return static_cast<std::uint32_t>(count); });
    return grid;
}

auto forced(const simulation_particle_step& step, Lowered held, const field_node& force, std::size_t number) -> std::expected<Lowered, scheduling_refusal> {
    return kind_of(force_kinds, force, "forces", number)
        .and_then([&](std::size_t bytes) { return row_of(held.rows, graph_of(step, force), force, bytes, "forces", number); })
        .transform([&](std::size_t first) {
            const bool flocks = force.type == simulation_particle_force_flock;
            const auto reach = flocks ? stated_at<simulation_particle_flock>(held.rows, first).reach : 0.0F;
            held.frame.company.reach = std::max(held.frame.company.reach, reach);
            held.flocks = held.flocks || flocks;
            return std::move(held);
        });
}

auto emitted(const simulation_particle_step& step, Lowered held, const field_node& source, std::size_t number) -> std::expected<Lowered, scheduling_refusal> {
    const auto& stated = *static_cast<const simulation_particle_shape_source*>(source.record);
    const std::array cut{stated.shape.field};
    const auto results = std::span{cut}.first(stated.shape.field != 0U ? 1U : 0U);
    const simulation_particle_shape_source outline{.shape = stated.shape};
    const field_node bare{.type = source.type, .record = &outline};
    Rows alone{};
    return row_of(alone, graph_of(step, bare, results), bare, sizeof(outline), "sources", number)
        .and_then([&](std::size_t) { return row_of(held.rows, graph_of(step, source, results), source, sizeof(stated), "sources", number); })
        .transform([&](std::size_t first) {
            const auto emission = stated_at<simulation_particle_shape_source>(held.rows, first).emission;
            std::span{held.frame.sources}[number] = static_cast<std::uint32_t>(first);
            held.batches.append_range(batches_of(emission, static_cast<std::uint32_t>(number), step.time, step.interval));
            held.outlines.push_back(std::move(alone));
            return std::move(held);
        });
}

auto handed(const simulation_particle_step& step, Lowered held, const field_node& source, std::size_t number) -> std::expected<Lowered, scheduling_refusal> {
    return row_of(held.rows, graph_of(step, source), source, sizeof(simulation_particle_child_source), "sources", number).transform([&](std::size_t first) {
        std::span{held.frame.sources}[number] = static_cast<std::uint32_t>(first);
        held.frame.offspring |= 1U << number;
        return std::move(held);
    });
}

auto lowered(const simulation_particle_step& step) -> std::expected<Lowered, scheduling_refusal> {
    const auto& design = *step.design;
    const auto each_of = [&](std::expected<Lowered, scheduling_refusal> held, std::span<const field_node> nodes, auto add) {
        return std::ranges::fold_left(std::views::enumerate(nodes), std::move(held), [&](std::expected<Lowered, scheduling_refusal> made, const auto& entry) {
            const auto& [index, node] = entry;
            return std::move(made).and_then([&](Lowered kept) { return add(std::move(kept), node, static_cast<std::size_t>(index)); });
        });
    };
    const auto moves = [&](Lowered held, const field_node& force, std::size_t number) { return forced(step, std::move(held), force, number); };
    const auto gives = [&](Lowered held, const field_node& source, std::size_t number) {
        return kind_of(source_kinds, source, "sources", number).and_then([&](std::size_t) {
            return source.type == simulation_particle_origin_child ? handed(step, std::move(held), source, number) : emitted(step, std::move(held), source, number);
        });
    };
    Lowered blank{
        .frame = {
            .domain = step.domain,
            .medium = design.medium,
            .seconds = static_cast<std::uint32_t>(std::floor(step.time)),
            .time = static_cast<float>(step.time - std::floor(step.time)),
            .interval = static_cast<float>(step.interval),
            .capacity = step.capacity,
            .overflow = design.overflow,
            .forces = static_cast<std::uint32_t>(design.force_count),
            .batches = 0U,
            .seed = design.seed,
            .flat = design.flat,
            .offspring = 0U,
            .company = {},
            .sources = {}
        }
    };
    return each_of(each_of(std::move(blank), data::outcomes::borrowed(design.forces, design.force_count), moves), data::outcomes::borrowed(design.sources, design.source_count), gives)
        .transform([&](Lowered made) {
            made.frame.company = made.flocks ? company_of(step.domain, made.frame.company.reach, step.capacity) : neighbor_grid{};
            made.frame.batches = static_cast<std::uint32_t>(made.batches.size());
            return made;
        });
}

// --- [PASSES]

auto weighed(Plan& plan, const Lowered& design) -> Resource {
    const auto cells = static_cast<std::uint32_t>(design.outlines.size()) * std::uint32_t{simulation_source_cells};
    const auto made = [&](Plan& apart) {
        const auto weights = apart.result(simulation_particles_role_weights, counts(cells));
        std::ranges::for_each(std::views::enumerate(design.outlines), [&](const auto& entry) {
            const auto& [index, outline] = entry;
            const auto before = std::ranges::fold_left(
                design.outlines | std::views::take(index), design.rows.pictures.size(), [](std::size_t sum, const Rows& earlier) static { return sum + earlier.pictures.size(); });
            const simulation_source_table table{
                .first = static_cast<std::uint32_t>(index) * std::uint32_t{simulation_source_cells},
                .whole = std::numeric_limits<std::uint32_t>::max() / cells,
                .time = outline.moving ? static_cast<float>(design.frame.seconds) + design.frame.time : 0.0F
            };
            auto handles = handles_of(apart, outline, simulation_particles_role_pictures + before);
            std::ranges::for_each(handles, [](Handle& handle) static { handle.record = 1U; });
            apart.update(
                {.function = "simulation_source_weights", .grid = {simulation_source_cells, 1U, 1U}}, weights, {.records = {Record{table}, Record{outline.bytes}}, .handles = std::move(handles)});
        });
        return scheduling::summed(apart, weights, cells);
    };
    return cells > 0U ? plan.prepared(simulation_particles_role_weights, counts(cells), made) : plan.scratch(buffer(sizeof(std::uint32_t), true));
}

auto pictures_of(const Lowered& made) -> std::vector<field_picture_slot> {
    auto slots = slots_of(made.rows);
    std::ranges::for_each(made.outlines, [&](const Rows& outline) { slots.append_range(slots_of(outline)); });
    return slots;
}

auto planned(const simulation_particle_step& step, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& design = *step.design;
    return every(within("capacity", step.capacity, 1.0, 0x1p26),
        within("sources", static_cast<double>(design.source_count), 0.0, simulation_particle_source_limit),
        within("forces", static_cast<double>(design.force_count), 0.0, simulation_particle_row_limit))
        .and_then([&] { return lowered(step); })
        .and_then([&](Lowered made) {
            return within("sources", static_cast<double>(made.batches.size()), 0.0, simulation_particle_batch_limit)
                .and_then([&] { return within("fields", static_cast<double>(pictures_of(made).size()), 0.0, simulation_particles_picture_limit); })
                .transform([&] { return std::move(made); });
        })
        .transform([&](const Lowered& made) {
            Plan plan{request, simulation_particles_role_store};
            const auto particles = buffer(std::uint64_t{step.capacity} * sizeof(simulation_particle));
            const auto places = counts(step.capacity);
            const auto store = buffer(sizeof(simulation_particle_store));
            const auto earlier = [&](simulation_particles_role role, const scheduling_resource& content, std::size_t least) {
                return plan.holds(role) ? plan.supplied(role, content) : plan.scratch(buffer(least, true));
            };
            const auto held = earlier(simulation_particles_role_before, particles, sizeof(simulation_particle));
            const auto held_order = earlier(simulation_particles_role_order_before, places, sizeof(std::uint32_t));
            const auto held_store = earlier(simulation_particles_role_store_before, store, sizeof(simulation_particle_store));
            const auto field = [&](simulation_particles_role role) { return plan.supplied(role, {.kind = scheduling_resource_kind_volume}); };
            const std::array air{field(simulation_particles_role_velocity), field(simulation_particles_role_faces), field(simulation_particles_role_walls)};
            const std::vector settings{Record{made.rows.bytes}, Record{made.frame}};
            const auto handles = handles_of(plan, made.rows, simulation_particles_role_pictures);
            const auto reads = [&](std::vector<Resource> buffers, Resource count) {
                buffers.append_range(air);
                buffers.push_back(count);
                return scheduling::Reads{.resources = std::move(buffers), .records = settings, .handles = handles};
            };
            const std::vector timed{Record{made.frame}, Record{made.batches}};
            const auto once = [](const char* function) static { return scheduling_pass{.function = function, .grid = {1U, 1U, 1U}}; };
            const auto over_each = [&](const char* function, Resource count) { return grouped(plan, step.capacity, scheduling_group_threads, count).over({.function = function}); };

            const auto sorted_company = [&] {
                const auto& [across, down, deep] = made.frame.company.cells;
                const auto placed = plan.run(over_each("simulation_particles_cells", held_store), pairs(step.capacity), {.resources = {held, held_order, held_store}, .records = {Record{made.frame}}});
                return scheduling::indexed(plan, placed, {.capacity = step.capacity, .buckets = across * down * deep}, held_store);
            };
            const auto company =
                made.flocks ? sorted_company() : Indexed{.starts = plan.scratch(buffer(sizeof(std::uint32_t), true)), .sorted = plan.scratch(buffer(2U * sizeof(std::uint32_t), true))};

            const auto next = plan.result(simulation_particles_role_particles, particles);
            const auto order = plan.result(simulation_particles_role_order, places);
            const auto next_store = plan.result(simulation_particles_role_store, store);
            const auto call = plan.run(once("simulation_particles_call"), buffer(sizeof(simulation_particle_call)), {.resources = {held_store}, .records = timed});
            const auto alive = plan.scratch(places);
            const auto given = plan.scratch(counts(made.frame.offspring != 0U ? step.capacity : 0U));
            plan.update(over_each("simulation_particles_step", held_store),
                std::array{next, alive, given},
                reads({held, held_order, call, company.starts, company.sorted}, held_store),
                scheduling_access_written);
            const auto sums = scheduling::summed(plan, alive, step.capacity, held_store);
            const auto children = made.frame.offspring != 0U ? scheduling::summed(plan, given, step.capacity, held_store) : given;
            scheduling::kept(plan, sums, step.capacity, held_store, order);
            const auto births = plan.scratch(buffer(sizeof(simulation_particle_births)));
            plan.update(once("simulation_particles_admit"), std::array{births, next_store}, {.resources = {held_store, sums, children, call}, .records = timed}, scheduling_access_written);
            plan.update(over_each("simulation_particles_bear", births),
                std::array{next, order},
                reads({births, sums, children, weighed(plan, made), held, held_order, company.starts, company.sorted}, births));
            return plan;
        });
}

}

// --- [ROWS]

auto row_of(Rows& rows, const field_graph& graph, const field_node& entry, std::size_t bytes, const char* control, std::size_t index) -> std::expected<std::size_t, scheduling_refusal> {
    std::array<std::byte, simulation_particle_record_bytes> record{};
    std::ranges::copy(data::outcomes::borrowed(static_cast<const std::byte*>(entry.record), bytes), record.begin());
    return rows.add(graph, record, entry.type).or_else([&](const field_lowered& lowered) -> std::expected<std::size_t, scheduling_refusal> { return refused(control, index, lowered.field); });
}

auto force_bytes(const field_node& force) -> std::size_t { return kind_of(force_kinds, force, "forces", 0U).value_or(0U); }

auto source_bytes(const field_node& source) -> std::size_t { return kind_of(source_kinds, source, "sources", 0U).value_or(0U); }

auto handles_of(scheduling::Plan& plan, const Rows& rows, std::size_t role) -> std::vector<scheduling::Handle> {
    return std::views::enumerate(rows.pictures) | std::views::transform([&](const auto& entry) {
        const auto& [index, picture] = entry;
        return Handle{.record = 0U, .offset = picture.offset, .texture = plan.supplied(static_cast<std::uint32_t>(role + static_cast<std::size_t>(index)), {})};
    }) | std::ranges::to<std::vector>();
}

// --- [PICTURES]

auto slots_of(const Rows& rows) -> std::vector<field_picture_slot> { return rows.pictures | std::views::transform(&Rows::Picture::slot) | std::ranges::to<std::vector>(); }

auto pictures(const simulation_particle_step& step) -> std::expected<std::vector<field_picture_slot>, scheduling_refusal> { return lowered(step).transform(pictures_of); }

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto simulation_particles_plan(const simulation_particle_step* step, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::simulation::planned(*step, *request); }, storage, size, refusal);
}

extern "C" auto simulation_particles_pictures_read(const simulation_particle_step* step, field_picture_slot* slots, std::size_t count) noexcept -> std::size_t {
    return graphics::simulation::named([&] { return graphics::simulation::pictures(*step); }, slots, count);
}

extern "C" auto simulation_particle_reading_type() noexcept -> const field_type* { return graphics::simulation::particle_fields.data(); }
