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
#include "data/outcomes/overloaded.hxx"
#include "data/outcomes/traversal.hxx"
#include "forces.h"
#include "graphics/scheduling/limits.hxx"
#include "graphics/scheduling/ordering.h"
#include "graphics/scheduling/ordering.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/fields/lowering.h"
#include "graphics/shading/fields/pictures.h"
#include "graphics/simulation/domain.h"
#include "graphics/simulation/domain.hxx"
#include "graphics/simulation/fields.h"
#include "graphics/simulation/fields.hxx"
#include "neighbors.h"
#include "solver.h"
#include "sources.h"
#include "state.h"

namespace graphics::simulation {

namespace {

using scheduling::buffer;
using scheduling::Control_name;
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
    std::vector<field_picture_slot> pictures{};
    std::uint32_t outlined{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ROWS]

auto instant_of(double time) -> simulation_instant {
    const auto whole = static_cast<float>(std::floor(time));
    return {.seconds = whole, .rest = static_cast<float>(time - double{whole})};
}

// --- [BIRTHS]

auto emit(std::vector<simulation_particle_batch>& batches, const simulation_particle_emission& emission, std::uint32_t source, double time, double interval) -> void {
    const auto start = double{emission.start};
    const auto end = std::min(time + interval, start + double{emission.length});
    const auto pulsed = emission.on > 0.0F && emission.off > 0.0F;
    const auto period = pulsed ? double{emission.on} + double{emission.off} : 0.0;
    const auto duration = double{pulsed ? emission.on : emission.length};
    const auto rate = double{emission.rate};
    const auto burst = static_cast<double>(emission.burst);
    const auto most = emission.most > 0U ? static_cast<double>(emission.most) : std::numeric_limits<double>::infinity();
    const auto given = [&](double elapsed) { return std::max(std::ceil(rate * elapsed - 0.5), 0.0); };
    const auto each = pulsed ? burst + given(duration) : 0.0;
    const auto first = pulsed ? std::max(std::floor((time - start) / period), 0.0) : 0.0;
    const auto batch = [&](double rank, double count, double opening, double spacing) {
        return simulation_particle_batch{
            .source = source,
            .count = static_cast<std::uint32_t>(std::min(std::clamp(most - rank, 0.0, count), double{std::numeric_limits<std::uint32_t>::max()})),
            .rank = static_cast<std::uint32_t>(std::fmod(rank, 0x1p32)),
            .first = static_cast<float>(opening - time),
            .spacing = static_cast<float>(spacing)
        };
    };
    const auto room = simulation_particle_batch_limit + 1UZ - batches.size();
    const auto pulses = std::views::indices(pulsed && each > 0.0 ? room + 1UZ : 1UZ)
                        | std::views::transform([&](std::size_t index) { return first + static_cast<double>(index); })
                        | std::views::take_while([&](double pulse) { return time < end && start + pulse * period < end && pulse * each < most; });
    const auto births = [&](double pulse) {
        const auto opening = start + pulse * period;
        const auto rank = pulse * each;
        const auto from = given(std::clamp(time - opening, 0.0, duration));
        const auto count = given(std::min(end - opening, duration)) - from;
        const auto moment = count > 0.0 ? opening + (from + 0.5) / rate : opening;
        return std::array{batch(rank, opening >= time ? burst : 0.0, opening, 0.0), batch(rank + burst + from, count, moment, count > 1.0 ? 1.0 / rate : 0.0)};
    };
    batches.append_range(pulses | std::views::transform(births) | std::views::join | std::views::filter([](const auto& entry) static {
        return entry.count > 0U;
    }) | std::views::take(static_cast<std::ptrdiff_t>(room)));
}

// --- [LOWERING]

auto company_of(const simulation_domain& domain, float reach, std::uint32_t capacity) -> simulation_neighbor_grid {
    constexpr auto cheap = 1U << 18U;
    const std::array sizes{domain.size.x, domain.size.y, domain.size.z};
    const auto cells_of = [&](double side) { return sizes | std::views::transform([side](float size) { return std::max(std::ceil(double{size} / side), 1.0); }); };
    const auto fits = [&](double side) { return std::ranges::fold_left(cells_of(side), 1.0, std::multiplies{}) <= std::max(capacity, cheap); };
    const auto widened = std::views::iota(0) | std::views::transform([reach](int doublings) { return std::ldexp(double{reach}, doublings); });
    const auto side = *std::ranges::find_if(widened, fits);
    simulation_neighbor_grid grid{.lower = domain.origin, .reach = static_cast<float>(side), .cells = {}, .stride = sizeof(simulation_particle) / sizeof(float)};
    std::ranges::transform(cells_of(side), std::begin(grid.cells), [](double count) static { return static_cast<std::uint32_t>(count); });
    return grid;
}

auto lowered(const simulation_particle_step& step) -> std::expected<Lowered, scheduling_refusal> {
    const auto& design = *step.design;
    const field_graph graph{
        .fields = design.fields,
        .field_count = design.field_count,
        .extent = {step.domain.size.x, step.domain.size.y},
        .time = static_cast<float>(step.time),
        .shutter = static_cast<float>(step.interval)
    };
    Lowered made{
        .frame = {
            .domain = step.domain,
            .medium = design.medium,
            .start = instant_of(step.time),
            .until = instant_of(step.time + step.interval),
            .interval = graph.shutter,
            .capacity = step.capacity,
            .overflow = design.overflow,
            .forces = static_cast<std::uint32_t>(design.force_count),
            .seed = design.seed,
            .flat = design.flat
        }
    };
    const auto force = [&](const auto& entry) {
        const auto& [index, node] = entry;
        return row_of(made.rows, graph, node, force_layout(node).size, "forces", static_cast<std::size_t>(index)).transform([&](std::size_t first) {
            const auto flock = [&] {
                const auto stated = made.rows.at<simulation_particle_flock>(first);
                const auto reach = stated.heeded > 0.0F ? stated.reach / static_cast<float>(simulation_neighbor_grid_most_shells) : stated.reach;
                return std::max(static_cast<float>(least_normal), reach);
            };
            made.frame.company.reach = std::max(made.frame.company.reach, node.type == simulation_particle_force_flock ? flock() : 0.0F);
        });
    };
    const auto source = [&](const auto& entry) {
        const auto& [index, node] = entry;
        const auto number = static_cast<std::uint32_t>(index);
        auto& lattice = std::span{made.frame.sources}[number];
        const auto cuts = data::outcomes::Overloaded{
            [&](const simulation_particle_grid_source& grid, std::array<double, 3> sides) {
                made.frame.grids |= 1U << number;
                std::ranges::transform(sides, sides.begin(), [&](double side) { return std::max(std::round(side / double{grid.width}), 1.0); });
                return sides;
            },
            [&](const simulation_particle_shape_source& shape, const std::array<double, 3>& sides) {
                emit(made.batches, shape.emission, number, step.time, step.interval);
                return std::ranges::fold_left(std::views::indices(std::countr_zero(std::uint32_t{simulation_source_cells})), std::array{1.0, 1.0, 1.0}, [&](std::array<double, 3> cells, int) {
                    const auto widest = std::ranges::max_element(std::views::indices(sides.size()), {}, [&](std::size_t axis) { return sides[axis] / cells[axis]; });
                    cells[*widest] *= 2.0;
                    return cells;
                });
            }
        };
        const auto rooted = [&]<typename Source>(const Source& stated) {
            constexpr bool grid = std::same_as<Source, simulation_particle_grid_source>;
            const Source outline{.shape = stated.shape};
            const field_node bare{.type = node.type, .record = &outline};
            Rows alone{};
            return row_of(alone, graph, grid ? node : bare, sizeof(Source), "sources", number, stated.shape.field)
                .and_then([&](std::size_t) { return row_of(made.rows, graph, node, sizeof(Source), "sources", number, stated.shape.field); })
                .and_then([&](std::size_t first) {
                    const auto held = made.rows.at<Source>(first);
                    const auto& extent = held.shape.extent;
                    const auto cells = cuts(held, {2.0 * double{extent.x}, 2.0 * double{extent.y}, design.flat != 0U ? 0.0 : 2.0 * double{extent.z}});
                    auto& before = grid ? made.frame.cells : made.outlined;
                    const auto count = std::ranges::fold_left(cells, 1.0, std::multiplies{});
                    return within("sources", count, 1.0, 0x1p26 - before, number + 1U).transform([&] {
                        lattice = {.row = static_cast<std::uint32_t>(first), .first = before};
                        std::ranges::transform(cells, std::begin(lattice.cells), [](double along) static { return static_cast<std::uint32_t>(along); });
                        made.tables.push_back({.rows = std::move(alone), .table = {.lattice = lattice, .source = number}, .gridded = grid});
                        before += static_cast<std::uint32_t>(count);
                    });
                });
        };
        const auto bytes = source_layout(node).size;
        switch (bytes > 0UZ ? static_cast<simulation_particle_origin>(node.type) : simulation_particle_origin_none) {
        case simulation_particle_origin_shape:
            return rooted(*static_cast<const simulation_particle_shape_source*>(node.record));
        case simulation_particle_origin_grid:
            return rooted(*static_cast<const simulation_particle_grid_source*>(node.record));
        case simulation_particle_origin_none:
        case simulation_particle_origin_child:
            return row_of(made.rows, graph, node, bytes, "sources", number).transform([&](std::size_t first) {
                lattice.row = static_cast<std::uint32_t>(first);
                made.frame.offspring |= 1U << number;
            });
        }
    };
    return every(within("sources", static_cast<double>(design.source_count), 0.0, simulation_particle_source_limit),
        within("forces", static_cast<double>(design.force_count), 0.0, simulation_particle_row_limit))
        .and_then([&] { return data::outcomes::each(std::views::enumerate(data::outcomes::borrowed(design.forces, design.force_count)), force); })
        .and_then([&] { return data::outcomes::each(std::views::enumerate(data::outcomes::borrowed(design.sources, design.source_count)), source); })
        .and_then([&] {
            made.pictures = std::ranges::fold_left(
                made.tables, pictures_in(made.rows), [](std::vector<field_picture_slot> known, const Tabled& table) static { return pictures_in(table.rows, std::move(known)); });
            return every(within("sources", static_cast<double>(made.batches.size()), 0.0, simulation_particle_batch_limit),
                within("fields", static_cast<double>(made.pictures.size()), 0.0, simulation_particles_picture_limit));
        })
        .transform([&] {
            const auto reach = made.frame.company.reach;
            made.frame.company = reach > 0.0F ? company_of(step.domain, reach, step.capacity) : simulation_neighbor_grid{};
            made.frame.batches = static_cast<std::uint32_t>(made.batches.size());
            return std::move(made);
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

auto tabled(Plan& plan, const Lowered& design, bool gridded) -> Resource {
    const auto cells = gridded ? design.frame.cells : design.outlined;
    const auto role = gridded ? simulation_particles_role_moments : simulation_particles_role_weights;
    const auto made = [&](Plan& apart) {
        const auto held = apart.result(role, counts(cells));
        const Bound_pictures bound{apart, simulation_particles_role_pictures, design.pictures};
        auto own = design.tables | std::views::filter([gridded](const Tabled& source) { return source.gridded == gridded; });
        std::ranges::for_each(own, [&](const Tabled& source) {
            auto table = source.table;
            table.whole = std::numeric_limits<std::uint32_t>::max() / cells;
            table.time = source.rows.moving ? design.frame.start.seconds + design.frame.start.rest : 0.0F;
            const auto count = std::ranges::fold_left(std::span{table.lattice.cells}, 1U, std::multiplies{});
            apart.update({.function = gridded ? "simulation_grid_moments" : "simulation_source_weights", .grid = {count, 1U, 1U}, .cut = scheduling_axis_flags_x},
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
    return every(bounded(step.domain), within("capacity", step.capacity, 1.0, 0x1p26)).and_then([&] { return lowered(step); }).transform([&](const Lowered& made) {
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
        const std::vector settings{made.rows.bytes.empty() ? Record{simulation_row{}} : Record{made.rows.bytes}, Record{made.frame}};
        const auto fields = scheduling::constant(simulation_constant_followed, made.rows.follows ? 1U : 0U);
        const auto handles = Bound_pictures{plan, simulation_particles_role_pictures, made.pictures}.handles(made.rows, 0U);
        const auto reads = [&](std::vector<Resource> buffers) {
            buffers.append_range(air);
            return scheduling::Reads{.resources = std::move(buffers), .records = settings, .constants = {fields}, .handles = handles};
        };
        const auto once = [](const char* function) static { return scheduling_pass{.function = function, .grid = {1U, 1U, 1U}}; };
        const auto groups = [&](Resource count) { return grouped(plan, step.capacity, scheduling_group_threads, count); };
        const auto living = groups(held_store);

        const auto sorted_company = [&] {
            const auto& [across, down, deep] = made.frame.company.cells;
            const auto placed = plan.run(living.over({.function = "simulation_particles_cells"}), pairs(step.capacity), {.resources = {held, held_order, held_store}, .records = {Record{made.frame}}});
            return scheduling::indexed(plan, placed, {.capacity = step.capacity, .buckets = across * down * deep}, held_store);
        };
        const auto company =
            made.frame.company.reach > 0.0F ? sorted_company() : Indexed{.starts = plan.scratch(buffer(sizeof(std::uint32_t), true)), .sorted = plan.scratch(buffer(2U * sizeof(std::uint32_t), true))};

        const auto next = plan.result(simulation_particles_role_particles, particles);
        const auto next_homes = plan.result(simulation_particles_role_homes, homes);
        const auto order = plan.result(simulation_particles_role_order, places);
        const auto next_store = plan.result(simulation_particles_role_store, store);
        const auto alive = plan.scratch(places);
        const auto children = plan.scratch(buffer(sizeof(std::uint32_t), true));
        plan.update(
            living.over({.function = "simulation_particles_step"}), std::array{next, next_homes, alive, children}, reads({held, held_homes, held_order, company.starts, company.sorted, held_store}));
        const auto sums = scheduling::summed(plan, alive, step.capacity, held_store);
        const auto weights = tabled(plan, made, false);
        const auto moments = tabled(plan, made, true);
        const auto cells = made.frame.cells;
        const auto loose = [&] {
            const auto now =
                plan.run({.function = "simulation_grids_leave", .grid = {cells, 1U, 1U}, .cut = scheduling_axis_flags_x}, counts(cells), {.resources = {moments}, .records = {Record{made.frame}}});
            return scheduling::summed(plan, now, cells);
        };
        const auto leaving = cells > 0U ? loose() : moments;
        const auto births = plan.scratch(buffer(sizeof(simulation_particle_births)));
        plan.update(once("simulation_particles_admit"),
            std::array{births, next_store},
            {.resources = {held_store, sums, children, leaving}, .records = {Record{made.frame, made.batches}}},
            scheduling_access_written);
        const std::array state{next, next_homes, order};
        plan.update(groups(births).over({.function = "simulation_particles_bear"}), state, reads({births, sums, leaving, moments, weights, held, company.starts, company.sorted}));

        const auto brood = plan.scratch(buffer(sizeof(simulation_particle_brood), true));
        std::ranges::for_each(std::views::indices(generations(made)), [&](std::uint32_t) {
            const auto asked = plan.run(groups(next_store).over({.function = "simulation_particles_give"}),
                places,
                {.resources = {next, next_homes, order, brood, next_store}, .records = settings, .constants = {fields}, .handles = handles});
            const auto owed = scheduling::summed(plan, asked, step.capacity, next_store);
            plan.update(once("simulation_particles_share"), std::array{brood, next_store}, {.resources = {owed}, .records = {Record{made.frame}}});
            plan.update(groups(brood).over({.function = "simulation_particles_hand"}), state, reads({births, sums, owed, held, company.starts, company.sorted, brood}));
        });
        return plan;
    });
}

}

// --- [ROWS]

auto row_of(Rows& rows, field_graph graph, const field_node& entry, std::size_t bytes, Control_name control, std::size_t index, std::uint32_t shape) -> std::expected<std::size_t, scheduling_refusal> {
    graph.controls = entry.controls;
    graph.control_count = entry.control_count;
    graph.results = &shape;
    graph.result_count = shape != 0U ? 1U : 0U;
    graph.added = particle_fields.data();
    graph.added_count = particle_fields.size();
    std::array<std::byte, simulation_particle_record_bytes> record{};
    std::ranges::copy(data::outcomes::borrowed(static_cast<const std::byte*>(entry.record), bytes), record.begin());
    const auto refusal = [&](std::uint32_t value) { return scheduling_refusal{.control = control.text, .value = static_cast<double>(value), .row = static_cast<std::uint32_t>(index) + 1U}; };
    return bytes > 0UZ ? rows.add(graph, record, entry.type).transform_error([&](const field_lowered& lowered) { return refusal(lowered.field); }) : std::unexpected{refusal(entry.type)};
}

auto force_layout(const field_node& force) -> Held_lists::Layout {
    constexpr std::array sizes{
        0UZ,
#define FORCE_BYTES(name) sizeof(simulation_particle_##name),
        SIMULATION_PARTICLE_FORCES(FORCE_BYTES)
#undef FORCE_BYTES
    };
    return {.size = force.type < sizes.size() ? sizes[force.type] : 0UZ};
}

auto source_layout(const field_node& source) -> Held_lists::Layout {
    constexpr std::array sizes{
        0UZ,
#define SOURCE_BYTES(name) sizeof(simulation_particle_##name##_source),
        SIMULATION_PARTICLE_SOURCES(SOURCE_BYTES)
#undef SOURCE_BYTES
    };
    return {.size = source.type < sizes.size() ? sizes[source.type] : 0UZ};
}

// --- [PICTURES]

auto pictures(const simulation_particle_step& step) -> std::expected<std::vector<field_picture_slot>, scheduling_refusal> {
    return lowered(step).transform([](Lowered&& made) static { return std::move(made).pictures; });
}

// --- [INTERFACE]

SCHEDULING_PLAN(simulation_particles, simulation_particle_step, step)

extern "C" auto simulation_particles_pictures_read(const simulation_particle_step* step, field_picture_slot* slots, std::size_t count) noexcept -> std::size_t {
    return named([&] { return pictures(*step); }, slots, count);
}

extern "C" auto simulation_particle_reading_type() noexcept -> const field_type* { return particle_fields.data(); }

}
