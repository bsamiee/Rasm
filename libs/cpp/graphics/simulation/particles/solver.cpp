#include "solver.hxx"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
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

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/traversal.hxx"
#include "forces.h"
#include "graphics/scheduling/ordering.h"
#include "graphics/scheduling/ordering.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/fields/lowering.h"
#include "graphics/shading/fields/pictures.h"
#include "graphics/simulation/domain.h"
#include "graphics/simulation/domain.hxx"
#include "graphics/simulation/fields.hxx"
#include "neighbors.h"
#include "solver.h"
#include "sources.h"
#include "state.h"

namespace graphics::simulation {

namespace {

using scheduling::buffer;
using scheduling::Control_name;
using scheduling::counting;
using scheduling::counts;
using scheduling::every;
using scheduling::grouped;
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

struct Tabled {
    Rows rows;
    simulation_source_table table{};
    bool gridded{};
};

struct Lowered {
    Rows rows{};
    simulation_particle_frame frame{};
    std::vector<simulation_particle_batch> batches{};
    std::vector<Tabled> tables{};
    std::uint32_t outlined{};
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

auto refused(Control_name control, std::size_t row, double value) -> std::unexpected<scheduling_refusal> {
    return std::unexpected{scheduling_refusal{.control = control.text, .value = value, .least = 0.0, .most = 0.0, .row = static_cast<std::uint32_t>(row) + 1U}};
}

auto instant_of(double time) -> simulation_instant {
    const auto whole = std::floor(time);
    return {.seconds = static_cast<std::uint32_t>(whole), .rest = static_cast<float>(time - whole)};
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

auto kind_of(std::span<const Kind> kinds, const field_node& entry, Control_name control, std::size_t index) -> std::expected<std::size_t, scheduling_refusal> {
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

auto company_of(const simulation_domain& domain, float reach, std::uint32_t capacity) -> simulation_neighbor_grid {
    constexpr auto cheap = 1U << 18U;
    const std::array sizes{domain.size.x, domain.size.y, domain.size.z};
    const auto least = std::max(double{reach}, least_normal);
    const auto cells_of = [&](double side) { return sizes | std::views::transform([side](float size) { return std::max(std::ceil(double{size} / side), 1.0); }); };
    const auto fits = [&](double side) { return std::ranges::fold_left(cells_of(side), 1.0, std::multiplies{}) <= std::max(capacity, cheap); };
    const auto widened = std::views::iota(0) | std::views::transform([least](int doublings) { return std::ldexp(least, doublings); });
    const auto side = *std::ranges::find_if(widened, fits);
    simulation_neighbor_grid grid{.lower = domain.origin, .reach = static_cast<float>(side), .cells = {}, .stride = sizeof(simulation_particle) / sizeof(float)};
    std::ranges::transform(cells_of(side), std::begin(grid.cells), [](double count) static { return static_cast<std::uint32_t>(count); });
    return grid;
}

auto forced(const simulation_particle_step& step, Lowered held, const field_node& force, std::size_t number) -> std::expected<Lowered, scheduling_refusal> {
    return kind_of(force_kinds, force, "forces", number)
        .and_then([&](std::size_t bytes) { return row_of(held.rows, graph_of(step, force), force, bytes, "forces", number); })
        .transform([&](std::size_t first) {
            const bool flocks = force.type == simulation_particle_force_flock;
            const auto cell = [](const simulation_particle_flock& flock) static { return flock.heeded > 0.0F ? flock.reach / static_cast<float>(simulation_neighbor_grid_most_shells) : flock.reach; };
            const auto reach = flocks ? cell(held.rows.at<simulation_particle_flock>(first)) : 0.0F;
            held.frame.company.reach = std::max(held.frame.company.reach, reach);
            held.flocks = held.flocks || flocks;
            return std::move(held);
        });
}

auto sides_of(const simulation_shape& shape, bool flat) -> std::array<double, 3> { return {2.0 * double{shape.extent.x}, 2.0 * double{shape.extent.y}, flat ? 0.0 : 2.0 * double{shape.extent.z}}; }

auto evenly_cut(const std::array<double, 3>& sides) -> std::array<double, 3> {
    return std::ranges::fold_left(std::views::indices(std::countr_zero(std::uint32_t{simulation_source_cells})), std::array{1.0, 1.0, 1.0}, [&](std::array<double, 3> cells, int) {
        const auto widest = std::ranges::max_element(std::views::indices(sides.size()), {}, [&](std::size_t axis) { return sides[axis] / cells[axis]; });
        cells[*widest] *= 2.0;
        return cells;
    });
}

auto cut_near(std::array<double, 3> sides, double width) -> std::array<double, 3> {
    std::ranges::transform(sides, sides.begin(), [width](double side) { return std::max(std::round(side / width), 1.0); });
    return sides;
}

template <typename Source, std::invocable<Lowered&, const Source&> Divide>
auto rooted(const simulation_particle_step& step, Lowered held, const field_node& source, const field_node& tabled, std::size_t number, Divide divide) -> std::expected<Lowered, scheduling_refusal> {
    const std::array cut{static_cast<const Source*>(source.record)->shape.field};
    const auto results = std::span{cut}.first(cut.front() != 0U ? 1U : 0U);
    Rows alone{};
    return row_of(alone, graph_of(step, tabled, results), tabled, sizeof(Source), "sources", number)
        .and_then([&](std::size_t) { return row_of(held.rows, graph_of(step, source, results), source, sizeof(Source), "sources", number); })
        .and_then([&](std::size_t first) {
            constexpr auto gridded = std::same_as<Source, simulation_particle_grid_source>;
            auto& before = gridded ? held.frame.cells : held.outlined;
            const auto cells = std::invoke(divide, held, held.rows.at<Source>(first));
            const auto count = std::ranges::fold_left(cells, 1.0, std::multiplies{});
            return within("sources", count, 1.0, 0x1p26 - before, static_cast<std::uint32_t>(number) + 1U).transform([&] {
                simulation_source_lattice lattice{.row = static_cast<std::uint32_t>(first), .first = before, .cells = {}};
                std::ranges::transform(cells, std::begin(lattice.cells), [](double along) static { return static_cast<std::uint32_t>(along); });
                std::span{held.frame.sources}[number] = lattice;
                held.tables.push_back({.rows = std::move(alone), .table = {.lattice = lattice, .source = static_cast<std::uint32_t>(number), .whole = 0U, .time = 0.0F}, .gridded = gridded});
                before += static_cast<std::uint32_t>(count);
                return std::move(held);
            });
        });
}

auto emitted(const simulation_particle_step& step, Lowered held, const field_node& source, std::size_t number) -> std::expected<Lowered, scheduling_refusal> {
    const simulation_particle_shape_source outline{.shape = static_cast<const simulation_particle_shape_source*>(source.record)->shape};
    const field_node bare{.type = source.type, .record = &outline};
    return rooted<simulation_particle_shape_source>(step, std::move(held), source, bare, number, [&](Lowered& kept, const simulation_particle_shape_source& stated) {
        kept.batches.append_range(batches_of(stated.emission, static_cast<std::uint32_t>(number), step.time, step.interval));
        return evenly_cut(sides_of(stated.shape, step.design->flat != 0U));
    });
}

auto loosened(const simulation_particle_step& step, Lowered held, const field_node& source, std::size_t number) -> std::expected<Lowered, scheduling_refusal> {
    return rooted<simulation_particle_grid_source>(step, std::move(held), source, source, number, [&](Lowered& kept, const simulation_particle_grid_source& stated) {
        kept.frame.grids |= 1U << number;
        return cut_near(sides_of(stated.shape, step.design->flat != 0U), double{stated.width});
    });
}

auto handed(const simulation_particle_step& step, Lowered held, const field_node& source, std::size_t number) -> std::expected<Lowered, scheduling_refusal> {
    return row_of(held.rows, graph_of(step, source), source, sizeof(simulation_particle_child_source), "sources", number).transform([&](std::size_t first) {
        std::span{held.frame.sources}[number].row = static_cast<std::uint32_t>(first);
        held.frame.offspring |= 1U << number;
        return std::move(held);
    });
}

auto rooted_as(simulation_particle_origin origin) {
    switch (origin) {
    case simulation_particle_origin_shape:
        return emitted;
    case simulation_particle_origin_grid:
        return loosened;
    case simulation_particle_origin_child:
    case simulation_particle_origin_none:
        return handed;
    }
    __builtin_verbose_trap("simulation", "a source gives birth in a way no case names");
}

auto lowered(const simulation_particle_step& step) -> std::expected<Lowered, scheduling_refusal> {
    const auto& design = *step.design;
    const auto each_of = [](std::span<const field_node> nodes, Lowered held, auto add) static {
        return data::outcomes::fold(std::views::enumerate(nodes), std::move(held), [&](Lowered kept, const auto& entry) {
            const auto& [index, node] = entry;
            return add(std::move(kept), node, static_cast<std::size_t>(index));
        });
    };
    const auto moves = [&](Lowered held, const field_node& force, std::size_t number) { return forced(step, std::move(held), force, number); };
    const auto gives = [&](Lowered held, const field_node& source, std::size_t number) {
        return kind_of(source_kinds, source, "sources", number).and_then([&](std::size_t) {
            return rooted_as(static_cast<simulation_particle_origin>(source.type))(step, std::move(held), source, number);
        });
    };
    Lowered blank{
        .frame = {
            .domain = step.domain,
            .medium = design.medium,
            .start = instant_of(step.time),
            .until = instant_of(step.time + step.interval),
            .interval = static_cast<float>(step.interval),
            .capacity = step.capacity,
            .overflow = design.overflow,
            .forces = static_cast<std::uint32_t>(design.force_count),
            .batches = 0U,
            .seed = design.seed,
            .flat = design.flat,
            .offspring = 0U,
            .grids = 0U,
            .cells = 0U,
            .company = {},
            .sources = {}
        }
    };
    return every(within("sources", static_cast<double>(design.source_count), 0.0, simulation_particle_source_limit),
        within("forces", static_cast<double>(design.force_count), 0.0, simulation_particle_row_limit))
        .and_then([&] { return each_of(data::outcomes::borrowed(design.forces, design.force_count), std::move(blank), moves); })
        .and_then([&](Lowered made) { return each_of(data::outcomes::borrowed(design.sources, design.source_count), std::move(made), gives); })
        .transform([&](Lowered made) {
            made.frame.company = made.flocks ? company_of(step.domain, made.frame.company.reach, step.capacity) : simulation_neighbor_grid{};
            made.frame.batches = static_cast<std::uint32_t>(made.batches.size());
            return made;
        });
}

auto generations(const Lowered& made) -> std::uint32_t {
    struct Walk {
        std::uint32_t parents;
        std::uint32_t found;
    };

    const auto children_of = [&](std::uint32_t parents) {
        const auto lattices = std::span{made.frame.sources};
        const auto descends = [&](std::size_t source) {
            return (made.frame.offspring >> source & 1U) != 0U && (made.rows.at<simulation_particle_child_source>(lattices[source].row).parents & parents) != 0U;
        };
        return std::ranges::fold_left(std::views::indices(lattices.size()) | std::views::filter(descends), 0U, [](std::uint32_t held, std::size_t source) static { return held | 1U << source; });
    };
    const auto further = [&](Walk walk, int) {
        const auto children = children_of(walk.parents);
        return Walk{.parents = children, .found = walk.found + (children != 0U ? 1U : 0U)};
    };
    return std::ranges::fold_left(std::views::indices(std::popcount(made.frame.offspring)), Walk{.parents = std::numeric_limits<std::uint32_t>::max(), .found = 0U}, further).found;
}

// --- [PASSES]

auto pictures_of(const Lowered& made) -> std::vector<field_picture_slot> {
    return std::ranges::fold_left(made.tables, pictures_in(made.rows), [](std::vector<field_picture_slot> known, const Tabled& source) static { return pictures_in(source.rows, std::move(known)); });
}

auto tabled(Plan& plan, const Lowered& design, bool gridded) -> Resource {
    const auto cells = gridded ? design.frame.cells : design.outlined;
    const auto role = gridded ? simulation_particles_role_moments : simulation_particles_role_weights;
    const auto made = [&](Plan& apart) {
        const auto held = apart.result(role, counts(cells));
        const Bound_pictures bound{apart, simulation_particles_role_pictures, pictures_of(design)};
        auto own = design.tables | std::views::filter([gridded](const Tabled& source) { return source.gridded == gridded; });
        std::ranges::for_each(own, [&](const Tabled& source) {
            auto table = source.table;
            table.whole = std::numeric_limits<std::uint32_t>::max() / cells;
            table.time = source.rows.moving ? static_cast<float>(design.frame.start.seconds) + design.frame.start.rest : 0.0F;
            apart.update(
                {.function = gridded ? "simulation_grid_moments" : "simulation_source_weights", .grid = {std::ranges::fold_left(std::span{table.lattice.cells}, 1U, std::multiplies{}), 1U, 1U}},
                held,
                {.records = {Record{table}, Record{source.rows.bytes}},
                    .constants = {scheduling::constant(simulation_constant_followed, source.rows.follows ? 1U : 0U)},
                    .handles = bound.handles(source.rows, 1U)});
        });
        return gridded ? held : scheduling::summed(apart, held, cells);
    };
    return cells > 0U ? plan.prepared(role, counts(cells), made) : plan.scratch(buffer(sizeof(std::uint32_t), true));
}

auto planned(const simulation_particle_step& step, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& design = *step.design;
    return every(bounded(step.domain), within("capacity", step.capacity, 1.0, 0x1p26))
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
            const auto homes = buffer(std::uint64_t{step.capacity} * sizeof(simulation_particle_home));
            const auto store = buffer(sizeof(simulation_particle_store));
            const auto earlier = [&](simulation_particles_role role, const scheduling_resource& content, std::size_t least) {
                return plan.holds(role) ? plan.supplied(role, content) : plan.scratch(buffer(least, true));
            };
            const auto held = earlier(simulation_particles_role_before, particles, sizeof(simulation_particle));
            const auto held_homes = earlier(simulation_particles_role_homes_before, homes, sizeof(simulation_particle_home));
            const auto held_order = earlier(simulation_particles_role_order_before, places, sizeof(std::uint32_t));
            const auto held_store = earlier(simulation_particles_role_store_before, store, sizeof(simulation_particle_store));
            const auto field = [&](simulation_particles_role role) { return plan.supplied(role, {.kind = scheduling_resource_kind_volume}); };
            const std::array air{field(simulation_particles_role_velocity), field(simulation_particles_role_faces), field(simulation_particles_role_walls)};
            const std::vector settings{Record{made.rows.bytes}, Record{made.frame}};
            const auto fields = scheduling::constant(simulation_constant_followed, made.rows.follows ? 1U : 0U);
            const auto handles = Bound_pictures{plan, simulation_particles_role_pictures, pictures_of(made)}.handles(made.rows, 0U);
            const auto reads = [&](std::vector<Resource> buffers, Resource count) {
                buffers.append_range(air);
                buffers.push_back(count);
                return scheduling::Reads{.resources = std::move(buffers), .records = settings, .constants = {fields}, .handles = handles};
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
            const auto next_homes = plan.result(simulation_particles_role_homes, homes);
            const auto order = plan.result(simulation_particles_role_order, places);
            const auto next_store = plan.result(simulation_particles_role_store, store);
            const auto alive = plan.scratch(places);
            const auto given = plan.scratch(counts(made.frame.offspring != 0U ? step.capacity : 0U));
            plan.update(over_each("simulation_particles_step", held_store),
                std::array{next, next_homes, alive, given},
                reads({held, held_homes, held_order, company.starts, company.sorted}, held_store),
                scheduling_access_written);
            const auto sums = scheduling::summed(plan, alive, step.capacity, held_store);
            const auto children = made.frame.offspring != 0U ? scheduling::summed(plan, given, step.capacity, held_store) : given;
            const auto weights = tabled(plan, made, false);
            const auto moments = tabled(plan, made, true);
            const auto cells = made.frame.cells;
            const auto loose = [&] {
                const auto now = plan.run({.function = "simulation_grids_leave", .grid = {cells, 1U, 1U}}, counts(cells), {.resources = {moments}, .records = {Record{made.frame}}});
                return scheduling::summed(plan, now, cells);
            };
            const auto leaving = cells > 0U ? loose() : moments;
            const auto births = plan.scratch(buffer(sizeof(simulation_particle_births)));
            plan.update(once("simulation_particles_admit"), std::array{births, next_store}, {.resources = {held_store, sums, children, leaving}, .records = timed}, scheduling_access_written);
            const auto kept = design.overflow == simulation_particle_overflow_oldest ? plan.run(over_each("simulation_particles_evict", held_store), places, {.resources = {sums, births}}) : sums;
            const auto survivors = scheduling::kept(plan, kept, step.capacity, held_store, order);
            plan.update(over_each("simulation_particles_bear", births),
                std::array{next, next_homes, survivors},
                reads({births, kept, leaving, moments, weights, held, company.starts, company.sorted}, births));

            const auto broods = std::views::indices(generations(made) + 1U)
                                | std::views::transform([&](std::uint32_t) { return plan.scratch(buffer(sizeof(simulation_particle_brood), true)); })
                                | std::ranges::to<std::vector>();
            std::ranges::for_each(broods | std::views::pairwise, [&](const auto& generation) {
                const auto& [before, brood] = generation;
                const auto asked = plan.run(over_each("simulation_particles_give", next_store),
                    places,
                    {.resources = {next, next_homes, order, before, next_store}, .records = settings, .constants = {fields}, .handles = handles});
                const auto owed = scheduling::summed(plan, asked, step.capacity, next_store);
                plan.update(once("simulation_particles_share"), std::array{brood, next_store}, {.resources = {owed}, .records = {Record{made.frame}}});
                plan.update(over_each("simulation_particles_hand", brood), std::array{next, next_homes, order}, reads({births, kept, owed, held, company.starts, company.sorted}, brood));
            });
            return plan;
        });
}

}

// --- [ROWS]

auto row_of(Rows& rows, const field_graph& graph, const field_node& entry, std::size_t bytes, Control_name control, std::size_t index) -> std::expected<std::size_t, scheduling_refusal> {
    std::array<std::byte, simulation_particle_record_bytes> record{};
    std::ranges::copy(data::outcomes::borrowed(static_cast<const std::byte*>(entry.record), bytes), record.begin());
    return rows.add(graph, record, entry.type).or_else([&](const field_lowered& lowered) -> std::expected<std::size_t, scheduling_refusal> { return refused(control, index, lowered.field); });
}

auto force_bytes(const field_node& force) -> std::size_t { return kind_of(force_kinds, force, "forces", 0U).value_or(0U); }

auto source_bytes(const field_node& source) -> std::size_t { return kind_of(source_kinds, source, "sources", 0U).value_or(0U); }

// --- [PICTURES]

auto pictures(const simulation_particle_step& step) -> std::expected<std::vector<field_picture_slot>, scheduling_refusal> { return lowered(step).transform(pictures_of); }

// --- [INTERFACE]

extern "C" auto simulation_particles_plan(const simulation_particle_step* step, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return scheduling::stated([&] { return planned(*step, *request); }, storage, size, refusal);
}

extern "C" auto simulation_particles_pictures_read(const simulation_particle_step* step, field_picture_slot* slots, std::size_t count) noexcept -> std::size_t {
    return named([&] { return pictures(*step); }, slots, count);
}

extern "C" auto simulation_particle_reading_type() noexcept -> const field_type* { return particle_fields.data(); }

}
