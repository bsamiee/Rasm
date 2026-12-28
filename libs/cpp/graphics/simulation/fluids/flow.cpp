#include "flow.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <exception>
#include <expected>
#include <iterator>
#include <limits>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "combustion.h"
#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/traversal.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/fields/lowering.h"
#include "graphics/simulation/domain.h"
#include "graphics/simulation/followed_rows.h"
#include "graphics/simulation/followed_rows.hpp"
#include "graphics/simulation/potentials/poisson.hpp"
#include "matter.h"

namespace graphics::simulation {

namespace {

using data::outcomes::borrowed;
using scheduling::as_role;
using scheduling::buffer;
using scheduling::constant;
using scheduling::each_row;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::Handle;
using scheduling::includes;
using scheduling::Kept;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::Reads;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto sources_list = offsetof(simulation_fluid_scene, sources) + 1U;
constexpr auto bodies_list = offsetof(simulation_fluid_scene, bodies) + 1U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Whole {
    simulation_fluid_numbers numbers;
    simulation_air air;
};

static_assert(offsetof(simulation_fluid_scene, fuel) == offsetof(Whole, numbers.fuel) && offsetof(simulation_fluid_scene, air) == offsetof(Whole, air));

struct Listed {
    Rows rows;
    std::vector<simulation_shape> totals{};
};

struct Lowered {
    Whole whole;
    Listed matter;
    Listed forces;
};

struct Course {
    std::vector<Lowered> steps;
    Whole end;
    Rows bodies;
    std::vector<field_picture_slot> pictures{};
};

struct Region {
    std::array<std::uint32_t, 3> first;
    std::array<std::uint32_t, 3> cells;
};

struct State {
    Resource velocity{};
    Resource pressure{};
    Resource matter{};
    Resource color{};
    Resource age{};
    Resource faces{};
};

struct Stage {
    simulation_domain domain;
    std::array<std::uint32_t, 3> coarse;
    std::array<std::uint32_t, 3> fine;
    std::vector<field_picture_slot> pictures;
    std::vector<Resource> bound;
    Resource faces;
    Resource walls;
    Resource skins;
    Resource burning;
    std::uint32_t cycles;
    bool curled;
};

struct Blank {
    Resource target;
    std::array<std::uint32_t, 3> cells;
    bool wanted;
};

struct Driven {
    Resource acceleration{};
    Resource loads{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SCENE]

auto sources_of(const simulation_fluid_scene& scene) -> std::span<const simulation_fluid_source> { return borrowed(scene.sources.first, scene.sources.count); }

auto bodies_of(const simulation_fluid_scene& scene) -> std::span<const simulation_body> { return borrowed(scene.bodies.first, scene.bodies.count); }

auto drives(const simulation_fluid_scene& scene, std::size_t list, std::size_t first, std::size_t length) -> bool {
    const auto meets = [&](const field_control& control) { return control.rows == list && control.offset < first + length && first < control.offset + control.lanes * sizeof(float); };
    return std::ranges::any_of(borrowed(scene.follows.controls, scene.follows.control_count), meets);
}

auto tracks(const simulation_fluid_scene& scene, simulation_quantity quantity) -> bool { return (scene.tracked >> static_cast<unsigned>(quantity) & 1U) != 0U; }

auto burns(const simulation_fluid_scene& scene) -> bool { return scene.fuel.rate > 0.0F || drives(scene, 0U, offsetof(simulation_fluid_scene, fuel.rate), sizeof(float)); }

auto curls(const simulation_fluid_scene& scene) -> bool { return scene.fluid.confinement > 0.0F || drives(scene, 0U, offsetof(simulation_fluid_scene, fluid.confinement), sizeof(float)); }

auto walls_off(const simulation_fluid_scene& scene) -> bool {
    const auto closed = [](const simulation_body& body) static { return !(body.openness > 0.0F); };
    return std::ranges::any_of(bodies_of(scene), closed) || drives(scene, bodies_list, offsetof(simulation_body, openness), sizeof(float));
}

auto warms(const simulation_fluid_scene& scene) -> bool {
    const auto warm = [](const simulation_body& body) static { return body.warming > 0.0F; };
    return std::ranges::any_of(bodies_of(scene), warm) || drives(scene, bodies_list, offsetof(simulation_body, warming), sizeof(float));
}

auto dyes(const simulation_fluid_scene& scene) -> bool {
    const auto colorful = [](const simulation_fluid_source& source) static {
        const auto& color = source.matter.color;
        return (source.rates.smoke > 0.0F && (color.x != 1.0F || color.y != 1.0F || color.z != 1.0F)) || source.rates.color > 0.0F;
    };
    return tracks(scene, simulation_quantity_color) || std::ranges::any_of(sources_of(scene), colorful)
           || drives(scene, sources_list, offsetof(simulation_fluid_source, matter.color), sizeof(packed_float3))
           || drives(scene, sources_list, offsetof(simulation_fluid_source, rates.color), sizeof(float));
}

auto seals(const simulation_fluid_step& step) -> bool {
    return std::ranges::none_of(std::views::zip(step.cells, step.domain.lower, step.domain.upper), [](const auto& axis) static {
        const auto& [count, lower, upper] = axis;
        return count > 1U && (lower == simulation_side_open || upper == simulation_side_open);
    });
}

// --- [REFUSALS]

auto refused(const field_lowered& lowered) -> scheduling_refusal {
    return {.control = "scene.follows.fields", .value = static_cast<double>(lowered.refusal), .least = 0.0, .most = 0.0, .row = lowered.field, .reserved = 0U};
}

auto divides(const simulation_fluid_step& step) -> std::expected<void, scheduling_refusal> {
    const simulation_domain counted{.size = {static_cast<float>(step.cells[0]), static_cast<float>(step.cells[1]), static_cast<float>(step.cells[2])}};
    std::array<std::uint32_t, 3> fitted{};
    simulation_domain_cells_read(&counted, 1.0F, fitted.data());
    const auto longest = std::ranges::max(step.cells);
    return each_row(std::views::zip(step.cells, fitted), [](const auto& axis, std::uint32_t row) static {
        const auto& [count, fit] = axis;
        return within("cells", count, fit, std::min(fit, std::uint32_t{simulation_most_side}), row);
    }).and_then([&] {
        return every(within("refinement", step.refinement, 1U, std::min(std::uint32_t{simulation_most_refinement}, std::uint32_t{simulation_most_side} / longest)),
            within("steps", step.steps, 1U, +simulation_most_steps),
            within("parts", step.parts, 1U, +simulation_most_parts),
            within("cycles", step.cycles, 1U, +simulation_most_cycles),
            within("air", step.air, 0.0, greatest_finite),
            within("time", step.time, 0.0, greatest_finite),
            within("interval", step.interval, 0.0, greatest_finite));
    });
}

auto bounded(const simulation_domain& domain) -> std::expected<void, scheduling_refusal> {
    return each_row(std::array{domain.size.x, domain.size.y, domain.size.z}, [](float size, std::uint32_t row) static {
        return within("domain.size", size, least_normal, greatest_finite, row);
    }).and_then([&] {
        return each_row(std::views::zip(domain.lower, domain.upper), [](const auto& ends, std::uint32_t row) static {
            const auto& [lower, upper] = ends;
            const bool joined = upper == simulation_side_periodic;
            return every(within("domain.upper", upper, +simulation_side_closed, +simulation_side_periodic, row),
                within("domain.lower", lower, joined ? +simulation_side_periodic : +simulation_side_closed, joined ? +simulation_side_periodic : +simulation_side_open, row));
        });
    });
}

auto supplied(const simulation_fluid_scene& scene) -> std::expected<void, scheduling_refusal> {
    const auto& air = scene.air;
    const auto& fuel = scene.fuel;
    const auto needed = burns(scene) ? least_normal : 0.0;
    const auto place_of = [&](const field_control& control) {
        const auto inside = [&](std::size_t list, std::size_t count, std::size_t length) {
            return control.rows == list && control.row < count && control.offset + control.lanes * sizeof(float) <= length;
        };
        return inside(0U, 1U, offsetof(simulation_fluid_scene, tracked)) || inside(sources_list, scene.sources.count, sizeof(simulation_fluid_source))
               || inside(bodies_list, scene.bodies.count, sizeof(simulation_body));
    };
    return every(within("scene.air.density", air.density, least_normal, greatest_finite),
        within("scene.air.temperature", air.temperature, air.expansion > 0.0F && !burns(scene) ? 0.0 : least_normal, greatest_finite),
        within("scene.air.oxygen", air.oxygen, needed, greatest_finite),
        within("scene.fuel.heat_capacity", fuel.heat_capacity, needed, greatest_finite),
        within("scene.fuel.ignition", fuel.ignition, needed, greatest_finite),
        within("scene.sources", scene.sources.count, 0U, +simulation_most_sources),
        within("scene.bodies", scene.bodies.count, 0U, +simulation_most_bodies))
        .and_then([&] {
            return each_row(sources_of(scene), [](const simulation_fluid_source& source, std::uint32_t row) static {
                return within("scene.sources.supply", source.supply, +simulation_supply_toward, +simulation_supply_total, row);
            });
        })
        .and_then([&] {
            return each_row(borrowed(scene.follows.controls, scene.follows.control_count),
                [&](const field_control& control, std::uint32_t row) { return within("scene.follows.controls", place_of(control) ? 1.0 : 0.0, 1.0, 1.0, row); });
        });
}

auto checked(const simulation_fluid_step& step) -> std::expected<void, scheduling_refusal> {
    return bounded(step.domain).and_then([&] { return divides(step); }).and_then([&] { return supplied(*step.scene); }).and_then([&] {
        const auto line = longest_line(step.domain, std::to_array(step.cells));
        const bool direct = !walls_off(*step.scene) && line > 0U && line <= pressure_longest_line;
        return within("even", step.even, 0U, direct ? 1U : 0U);
    });
}

// --- [LOWERING]

constexpr auto lies = [](const field_control& control, std::size_t first, std::size_t last) static { return control.offset >= first && control.offset < last; };

constexpr auto holds_everywhere = [](const field_control& control) static {
    return lies(control, offsetof(simulation_fluid_scene, fluid.wind), offsetof(simulation_fluid_scene, fluid.drag))
           || lies(control, offsetof(simulation_fluid_scene, fluid.diffusivity), offsetof(simulation_fluid_scene, fluid.confinement))
           || lies(control, offsetof(simulation_fluid_scene, fluid.sharpness), offsetof(simulation_fluid_scene, fuel))
           || lies(control, offsetof(simulation_fluid_scene, fuel.weight), offsetof(simulation_fluid_scene, air))
           || lies(control, offsetof(simulation_fluid_scene, air), offsetof(simulation_fluid_scene, tracked));
};

constexpr auto feeds_fire = [](const field_control& control) static { return lies(control, offsetof(simulation_fluid_scene, fuel), offsetof(simulation_fluid_scene, air)); };

constexpr auto fades = [](const field_control& control) static { return lies(control, offsetof(simulation_fluid_scene, fluid.fading), offsetof(simulation_fluid_scene, fluid.viscosity)); };

auto chosen(std::span<const field_control> controls, auto taken) -> std::vector<field_control> { return controls | std::views::filter(taken) | std::ranges::to<std::vector>(); }

template <typename Row>
auto stated_at(const Rows& rows, std::size_t first) -> Row {
    Row taken{};
    std::ranges::copy(std::span{rows.bytes}.subspan(first + sizeof(simulation_row), sizeof(taken)), std::as_writable_bytes(std::span{&taken, 1UZ}).begin());
    return taken;
}

auto gives(const simulation_fluid_source& source, std::span<const field_control> controls) -> bool {
    constexpr auto first = offsetof(simulation_fluid_source, rates);
    const auto rates = std::bit_cast<std::array<float, sizeof(simulation_matter_rates) / sizeof(float)>>(source.rates);
    return std::ranges::any_of(rates, [](float rate) static { return rate > 0.0F; })
           || std::ranges::any_of(controls, [](const field_control& control) static { return lies(control, first, first + sizeof(simulation_matter_rates)); });
}

auto pushes(const simulation_fluid_source& source, std::span<const field_control> controls) -> bool {
    return source.push > 0.0F || source.expansion > 0.0F || std::hypot(source.force.x, source.force.y, source.force.z) > 0.0F
           || std::ranges::any_of(controls, [](const field_control& control) static { return lies(control, offsetof(simulation_fluid_source, push), offsetof(simulation_fluid_source, active)); });
}

auto reached(const simulation_shape& stated, std::span<const field_control> controls) -> simulation_shape {
    constexpr auto everywhere = std::numeric_limits<float>::infinity();
    const bool moves = std::ranges::any_of(controls, [](const field_control& control) static { return lies(control, offsetof(simulation_shape, radius), sizeof(simulation_shape)); });
    return moves ? simulation_shape{.extent = {everywhere, everywhere, everywhere}} : stated;
}

auto listed(const simulation_fluid_scene& scene, Field_moment moment, const simulation_fluid_numbers& numbers, std::span<const field_control> controls, auto takes)
    -> std::expected<Listed, field_lowered> {
    const auto feed = [&](Listed held, const auto& entry) -> std::expected<Listed, field_lowered> {
        const auto& [index, source] = entry;
        const auto own = controls_of(scene.follows, sources_list, static_cast<std::size_t>(index));
        const auto active = std::min(double{source.active.y} - moment.time, moment.interval) - std::max(double{source.active.x} - moment.time, 0.0);
        const bool counted = source.supply == simulation_supply_total;
        const simulation_fluid_feed given{.source = source, .active = static_cast<float>(active), .slot = counted ? static_cast<std::uint32_t>(held.totals.size()) + 1U : 0U};
        const auto first = held.rows.bytes.size();
        const auto added = [&](Rows rows) {
            held.totals.append_range(std::views::repeat(reached(stated_at<simulation_fluid_feed>(rows, first).source.shape, own), counted ? 1 : 0));
            held.rows = std::move(rows);
            return std::move(held);
        };
        return active > 0.0 && takes(source, own) ? followed(std::move(held.rows), scene.follows, own, source.shape.field, given, moment).transform(added)
                                                  : std::expected<Listed, field_lowered>{std::move(held)};
    };
    return followed(Rows{}, scene.follows, controls, 0U, numbers, moment).and_then([&](Rows rows) {
        return data::outcomes::fold(std::views::enumerate(sources_of(scene)), Listed{.rows = std::move(rows)}, feed);
    });
}

auto settled(const simulation_fluid_scene& scene, Field_moment moment) -> std::expected<Whole, scheduling_refusal> {
    const auto controls = chosen(controls_of(scene.follows, 0U), holds_everywhere);
    const auto graph = graph_of(scene.follows, controls, moment);
    Whole whole{.numbers = {.fluid = scene.fluid, .fuel = scene.fuel}, .air = scene.air};
    const field_storage storage{.record = &whole};
    const auto lowered = field_graph_lower(&graph, &storage);
    const auto stated = borrowed(scene.follows.controls, scene.follows.control_count);
    const auto place = std::ranges::find_if(stated, [](const field_control& control) static { return control.rows == 0U && holds_everywhere(control); });
    const auto row = static_cast<std::uint32_t>(std::ranges::distance(stated.begin(), place)) + 1U;
    return lowered.refusal != field_refusal_none ? std::expected<Whole, scheduling_refusal>{std::unexpected{refused(lowered)}}
                                                 : within("scene.follows.controls", lowered.bytes, 0U, 0U, row).transform([&] { return whole; });
}

auto lowered_at(const simulation_fluid_scene& scene, Field_moment moment) -> std::expected<Lowered, scheduling_refusal> {
    const auto own = controls_of(scene.follows, 0U);
    const bool mixes = scene.fuel.mixing > 0.0F || std::ranges::any_of(own, feeds_fire);
    const auto lifts = [](const field_control& control) static { return control.offset < offsetof(simulation_fluid_scene, fluid.wind); };
    const auto changing = chosen(own, [&](const field_control& control) { return !holds_everywhere(control) && (feeds_fire(control) || fades(control) || (mixes && lifts(control))); });
    const auto moving = chosen(own, [](const field_control& control) static { return !holds_everywhere(control) && !feeds_fire(control) && !fades(control); });
    const auto numbers_in = [](const Listed& list) static { return stated_at<simulation_fluid_numbers>(list.rows, 0U); };
    return settled(scene, moment).and_then([&](const Whole& whole) {
        return listed(scene, moment, whole.numbers, changing, gives)
            .and_then([&](Listed matter) {
                return listed(scene, moment, numbers_in(matter), moving, pushes).transform([&](Listed forces) {
                    return Lowered{.whole = {.numbers = numbers_in(forces), .air = whole.air}, .matter = std::move(matter), .forces = std::move(forces)};
                });
            })
            .transform_error(refused);
    });
}

auto whole_at(simulation_fluid_scene scene, Field_moment moment) -> std::expected<Whole, scheduling_refusal> {
    scene.sources.count = 0U;
    return lowered_at(scene, moment).transform([](const Lowered& lowered) static { return lowered.whole; });
}

auto place_of(std::span<const field_picture_slot> known, const field_picture_slot& slot) -> std::size_t {
    const auto same = [&](const field_picture_slot& other) { return other.texture == slot.texture && other.path == slot.path && other.content == slot.content && other.form == slot.form; };
    return static_cast<std::size_t>(std::ranges::distance(known.begin(), std::ranges::find_if(known, same)));
}

auto pictures_of(const Course& course) -> std::vector<field_picture_slot> {
    std::vector<field_picture_slot> known{};
    const auto add = [&](const Rows& rows) {
        std::ranges::for_each(rows.pictures, [&](const Rows::Picture& picture) { known.append_range(std::views::repeat(picture.slot, place_of(known, picture.slot) < known.size() ? 0 : 1)); });
    };
    add(course.bodies);
    std::ranges::for_each(course.steps, [&](const Lowered& step) {
        add(step.matter.rows);
        add(step.forces.rows);
    });
    return known;
}

auto course_of(const simulation_fluid_step& step) -> std::expected<Course, scheduling_refusal> {
    const auto& scene = *step.scene;
    const auto steps = step.interval > 0.0 ? step.steps : 0U;
    const auto moment_of = [&](std::uint32_t at) { return Field_moment{.time = step.time + at * step.interval / step.steps, .interval = step.interval / step.steps}; };
    return data::outcomes::traverse(std::views::indices(steps), [&](std::uint32_t at) { return lowered_at(scene, moment_of(at)); }).and_then([&](std::vector<Lowered> divided) {
        return whole_at(scene, {.time = step.time + step.interval, .interval = step.interval}).and_then([&](const Whole& end) {
            return followed(Rows{}, scene.follows, bodies_list, bodies_of(scene), {.time = step.time, .interval = step.interval}).transform_error(refused).and_then([&](Rows bodies) {
                Course course{.steps = std::move(divided), .end = end, .bodies = std::move(bodies)};
                course.pictures = pictures_of(course);
                return within("scene.follows.fields", course.pictures.size(), 0U, +simulation_fluid_picture_limit).transform([&] { return std::move(course); });
            });
        });
    });
}

auto ended(const simulation_fluid_step& step) noexcept -> Whole {
    const auto& scene = *step.scene;
    const Whole stated{.numbers = {.fluid = scene.fluid, .fuel = scene.fuel}, .air = scene.air};
    const auto length = step.interval / std::max(step.steps, 1U);
    try {
        return whole_at(scene, {.time = step.time + step.interval - length, .interval = length}).value_or(stated);
    } catch (const std::exception&) {
        return stated;
    }
}

// --- [REGIONS]

auto covered(const simulation_domain& domain, const std::array<std::uint32_t, 3>& cells, std::span<const simulation_shape> shapes) -> Region {
    constexpr auto endless = std::numeric_limits<float>::infinity();
    const std::array origin{domain.origin.x, domain.origin.y, domain.origin.z};
    const std::array size{domain.size.x, domain.size.y, domain.size.z};
    const auto spacing = [&](std::size_t axis) { return size[axis] / static_cast<float>(cells[axis]); };
    const auto narrowest = std::ranges::min(std::views::indices(3UZ) | std::views::transform([&](std::size_t axis) { return cells[axis] > 1U ? spacing(axis) : endless; }));
    Region region{};
    std::ranges::for_each(std::views::indices(3UZ), [&](std::size_t axis) {
        const auto place = [&](float point) { return std::fmin(std::fmax((point - origin[axis]) / spacing(axis), 0.0F), static_cast<float>(cells[axis])); };
        const auto ends = [&](const simulation_shape& shape) {
            const std::array sides{shape.extent.x, shape.extent.y, shape.extent.z};
            const std::array center{shape.center.x, shape.center.y, shape.center.z};
            const bool turned = std::hypot(shape.turn.x, shape.turn.y, shape.turn.z) > 0.0F;
            const auto wide = std::fmax(turned ? std::hypot(sides[0], sides[1], sides[2]) : sides[axis], narrowest) + narrowest;
            return std::array{std::floor(place(center[axis] - wide)), std::ceil(place(center[axis] + wide))};
        };
        const auto [first, last] = std::ranges::fold_left(shapes | std::views::transform(ends), std::array{static_cast<float>(cells[axis]), 0.0F}, [](const auto& held, const auto& next) static {
            return std::array{std::fmin(held[0], next[0]), std::fmax(held[1], next[1])};
        });
        region.first[axis] = static_cast<std::uint32_t>(first);
        region.cells[axis] = static_cast<std::uint32_t>(std::fmax(last - first, 0.0F));
    });
    return region;
}

// --- [PASSES]

auto handles_of(const Stage& stage, const Rows& rows) -> std::vector<Handle> {
    return rows.pictures
           | std::views::transform([&](const Rows::Picture& picture) { return Handle{.record = 1U, .offset = picture.offset, .texture = stage.bound[place_of(stage.pictures, picture.slot)]}; })
           | std::ranges::to<std::vector>();
}

auto run(Plan& plan, const char* function, const std::array<std::uint32_t, 3>& cells, std::vector<Resource> targets, const Reads& reads, double weight = 1.0) -> void {
    plan.update({.function = function, .grid = {cells[0], cells[1], cells[2]}, .cut = scheduling_axis_flags_all, .weight = static_cast<float>(weight)}, targets, reads, scheduling_access_written);
}

auto fed(const Stage& stage, simulation_fluid_frame frame, const Rows& rows, std::vector<Resource> resources) -> Reads {
    frame.sources = rows.count - 1U;
    return {
        .resources = std::move(resources),
        .records = {Record{frame}, Record{rows.bytes}},
        .constants = {constant(simulation_constant_followed, rows.follows ? 1U : 0U)},
        .handles = handles_of(stage, rows)
    };
}

auto pressed(Plan& plan, const Stage& stage, const simulation_fluid_frame& frame, Resource loads, const Equation& equation, Resource guess) -> void {
    const auto weights = plan.scratch(grid_of(scheduling_format_rgba16_float, stage.coarse));
    run(plan, "simulation_weights", stage.coarse, {weights, guess != Resource::none ? equation.pressure : Resource::none}, {.resources = {loads, stage.faces, guess}, .records = {Record{frame}}});
    const Multigrid grid{plan, stage.domain, {.cells = stage.coarse, .kind = scheduling_resource_kind_volume, .faces = weights}};
    std::ranges::for_each(std::views::indices(stage.cycles), [&](std::uint32_t) { grid.cycle(plan, equation, true); });
}

auto divided(Plan& plan, const Stage& stage, const Lowered& given, const simulation_fluid_frame& frame, const State& from, const State& into) -> Driven {
    const auto& coarse = stage.coarse;
    const auto& fine = stage.fine;
    const auto made = [&](scheduling_format format, const std::array<std::uint32_t, 3>& cells, bool wanted = true) { return wanted ? plan.scratch(grid_of(format, cells)) : Resource::none; };
    const auto alone = [&](std::vector<Resource> resources) { return Reads{.resources = std::move(resources), .records = {Record{frame}}}; };
    const auto count_of = [](const std::array<std::uint32_t, 3>& cells) static { return double{cells[0]} * double{cells[1]} * double{cells[2]}; };
    const auto& [matter_rows, totals] = given.matter;
    const auto& force_rows = given.forces.rows;
    const auto balance = plan.scratch(buffer(sizeof(simulation_balance), true));
    const auto parts = plan.scratch(buffer(std::max(totals.size(), 1UZ) * sizeof(simulation_fluid_part), true));

    // --- [MATTER]

    const State draft{
        .matter = made(scheduling_format_rgba16_float, fine),
        .color = made(scheduling_format_rgba16_float, fine, into.color != Resource::none),
        .age = made(scheduling_format_rg16_float, fine, into.age != Resource::none)
    };
    const auto region = covered(stage.domain, fine, totals);
    std::ranges::for_each(std::views::repeat(region, std::ranges::contains(region.cells, 0U) ? 0 : 1), [&](const Region& reached) {
        plan.update({.function = "simulation_matter_part",
                        .grid = {reached.cells[0], reached.cells[1], reached.cells[2]},
                        .origin = {reached.first[0], reached.first[1], reached.first[2]},
                        .cut = scheduling_axis_flags_all,
                        .weight = static_cast<float>(matter_rows.count)},
            parts,
            fed(stage, frame, matter_rows, {from.matter, stage.faces}));
    });
    run(plan,
        "simulation_matter_change",
        fine,
        {draft.matter, draft.color, draft.age, stage.burning},
        fed(stage, frame, matter_rows, {from.matter, from.color, from.age, stage.faces, stage.skins, from.faces, from.velocity, parts}),
        matter_rows.count);
    const auto loads = made(scheduling_format_rg16_float, coarse);
    run(plan, "simulation_matter_weigh", coarse, {loads}, alone({draft.matter, stage.burning}), count_of(fine) / count_of(coarse));

    // --- [FORCES]

    const auto curl = made(scheduling_format_rgba16_float, coarse, stage.curled);
    std::ranges::for_each(std::views::repeat(curl, stage.curled ? 1 : 0), [&](Resource target) { run(plan, "simulation_vorticity", coarse, {target}, alone({from.velocity})); });
    const auto acceleration = made(scheduling_format_rgba16_float, coarse);
    run(plan, "simulation_forces", coarse, {acceleration, balance}, fed(stage, frame, force_rows, {from.velocity, curl, loads, stage.faces}), force_rows.count);
    const auto predicted = made(scheduling_format_rgba16_float, coarse);
    run(plan, "simulation_velocity_predict", coarse, {predicted}, alone({from.velocity, stage.faces}));
    const auto provisional = made(scheduling_format_rgba16_float, coarse);
    run(plan, "simulation_velocity", coarse, {provisional}, fed(stage, frame, force_rows, {from.velocity, stage.faces, predicted, acceleration, loads, stage.walls}));

    // --- [PRESSURE]

    const Equation equation{.pressure = into.pressure, .source = made(scheduling_format_r32_float, coarse)};
    run(plan, "simulation_divergence", coarse, {equation.source}, alone({provisional, stage.faces, stage.walls, acceleration, balance}));
    frame.even != 0U ? solve_spectrally(plan, stage.domain, coarse, equation) : pressed(plan, stage, frame, loads, equation, from.pressure);
    run(plan, "simulation_project", coarse, {into.velocity}, alone({provisional, into.pressure, loads, stage.faces, stage.walls}));

    // --- [TRANSPORT]

    const auto drained = made(scheduling_format_r32_float, fine);
    run(plan, "simulation_matter_drain", fine, {drained}, alone({into.velocity, stage.faces, provisional, into.pressure, loads}), 6.0);
    std::ranges::for_each(std::views::indices(frame.parts), [&](std::uint32_t part) {
        const auto& held = part % 2U == 0U ? draft : into;
        const auto& next = part % 2U == 0U ? into : draft;
        auto carried = frame;
        carried.part = part;
        const bool stained = into.color != Resource::none || into.age != Resource::none;
        run(plan,
            "simulation_matter_carry",
            fine,
            {next.matter, next.color, next.age},
            {.resources = {held.matter, held.color, held.age, into.velocity, stage.faces, drained, provisional, into.pressure, loads, stage.burning}, .records = {Record{carried}}},
            stained ? 12.0 : 6.0);
    });
    return {.acceleration = acceleration, .loads = loads};
}

auto planned(const simulation_fluid_step& step, scheduling_request request) -> std::expected<Plan, scheduling_refusal> {
    return checked(step).and_then([&] { return course_of(step); }).transform([&](const Course& course) {
        const auto& scene = *step.scene;
        const auto coarse = std::to_array(step.cells);
        auto fine = coarse;
        std::ranges::transform(coarse, fine.begin(), [&](std::uint32_t count) { return count > 1U ? count * step.refinement : count; });
        request.wanted |= std::uint64_t{1} << static_cast<unsigned>(simulation_fluid_role_matter);
        Plan plan{request, simulation_fluid_role_matter};

        // --- [STATE]

        const auto kept = [&](simulation_fluid_role role, scheduling_format format, const std::array<std::uint32_t, 3>& cells, bool wanted = true) {
            auto content = grid_of(format, cells);
            content.role = role;
            return wanted || includes(request.kept, role) ? plan.kept(role, content) : Kept{.previous = Resource::none, .next = Resource::none};
        };
        const auto velocity = kept(simulation_fluid_role_velocity, scheduling_format_rgba16_float, coarse);
        const auto pressure = kept(simulation_fluid_role_pressure, scheduling_format_r32_float, coarse);
        const auto matter = kept(simulation_fluid_role_matter, scheduling_format_rgba16_float, fine);
        const auto color = kept(simulation_fluid_role_color, scheduling_format_rgba16_float, fine, dyes(scene));
        const auto age = kept(simulation_fluid_role_age, scheduling_format_rg16_float, fine, tracks(scene, simulation_quantity_age));
        const auto faces = kept(simulation_fluid_role_faces, scheduling_format_rgba16_float, coarse, !bodies_of(scene).empty());
        const State next{.velocity = velocity.next, .pressure = pressure.next, .matter = matter.next, .color = color.next, .age = age.next, .faces = faces.next};
        const State held{.velocity = velocity.previous, .pressure = pressure.previous, .matter = matter.previous, .color = color.previous, .age = age.previous, .faces = faces.previous};
        const bool empty = course.steps.empty();
        const bool starts = empty || std::ranges::contains(std::array{held.velocity, held.pressure, held.matter}, Resource::none);
        const State blank{.velocity = next.velocity, .matter = next.matter};
        const State onward{.velocity = next.velocity, .matter = next.matter, .color = next.color, .age = next.age};

        // --- [RECORDS]

        const auto frames = step.interval > 0.0 ? std::fmod(std::round(step.time / step.interval), 0x1p32) : 0.0;
        const auto first_turn = static_cast<std::uint32_t>(frames) * step.steps;
        const auto stated = [&](const Whole& whole, double time, double interval) {
            return simulation_fluid_frame{
                .domain = step.domain,
                .numbers = whole.numbers,
                .air = whole.air,
                .time = static_cast<float>(time),
                .interval = static_cast<float>(interval),
                .even = step.even,
                .sealed = seals(step) ? 1U : 0U,
                .parts = step.parts | 1U,
                .turn = first_turn
            };
        };

        // --- [SURROUNDINGS]

        const auto picture = [&](std::uint32_t place) { return plan.supplied(static_cast<std::uint32_t>(simulation_fluid_role_pictures) + place, content_of(course.pictures[place])); };
        const bool walled = next.faces != Resource::none;
        const auto walls = grid_of(scheduling_format_rgba16_float, coarse);
        const Stage stage{
            .domain = step.domain,
            .coarse = coarse,
            .fine = fine,
            .pictures = course.pictures,
            .bound = std::views::indices(static_cast<std::uint32_t>(course.pictures.size())) | std::views::transform(picture) | std::ranges::to<std::vector>(),
            .faces = next.faces,
            .walls = walled ? plan.result(simulation_fluid_role_walls, walls) : Resource::none,
            .skins = walled && warms(scene) ? plan.scratch(walls) : Resource::none,
            .burning = plan.result(simulation_fluid_role_burning, grid_of(scheduling_format_rg16_float, fine)),
            .cycles = step.cycles,
            .curled = curls(scene)
        };
        const simulation_standing standing{.domain = step.domain, .bodies = course.bodies.count, .time = static_cast<float>(step.time), .interval = static_cast<float>(step.interval)};
        std::ranges::for_each(std::views::repeat(course.bodies, walled ? 1 : 0), [&](Rows bodies) {
            bodies.bytes.resize(std::max(bodies.bytes.size(), sizeof(simulation_row)));
            run(plan,
                "simulation_walls",
                coarse,
                {stage.faces, stage.walls, stage.skins},
                {.records = {Record{standing}, Record{bodies.bytes}}, .constants = {constant(simulation_constant_followed, bodies.follows ? 1U : 0U)}, .handles = handles_of(stage, bodies)},
                std::max(bodies.count, 1U));
        });
        const std::array blanks{
            Blank{.target = next.velocity, .cells = coarse, .wanted = starts},
            Blank{.target = next.pressure, .cells = coarse, .wanted = starts},
            Blank{.target = next.matter, .cells = fine, .wanted = starts},
            Blank{.target = next.color, .cells = fine, .wanted = empty},
            Blank{.target = next.age, .cells = fine, .wanted = empty},
            Blank{.target = stage.burning, .cells = fine, .wanted = empty}
        };
        std::ranges::for_each(blanks | std::views::filter([](const Blank& entry) static { return entry.wanted && entry.target != Resource::none; }),
            [&](const Blank& entry) { run(plan, "simulation_clear", entry.cells, {entry.target}, {}); });

        // --- [STEPS]

        const auto length = step.interval / step.steps;
        const auto last = std::ranges::fold_left(std::views::enumerate(course.steps), Driven{}, [&](const Driven&, const auto& entry) {
            const auto& [index, given] = entry;
            const auto at = static_cast<std::uint32_t>(index);
            const auto counted_from = at > 0U ? course.steps[at - 1U].whole.air.temperature : step.air;
            auto frame = stated(given.whole, step.time + at * length, length);
            frame.rebased = counted_from > 0.0F && (at > 0U || !starts) ? counted_from - given.whole.air.temperature : 0.0F;
            frame.turn += at;
            return divided(plan, stage, given, frame, at > 0U ? onward : starts ? blank : held, next);
        });

        // --- [RESULTS]

        const auto end = stated(course.end, step.time + step.interval, step.interval);
        const auto shown = [&](simulation_fluid_role role, scheduling_format format) { return as_role(role, grid_of(format, coarse)); };
        const auto flat = coarse[2] == 1U ? as_role(simulation_fluid_role_picture, grid_of(scheduling_format_rg16_float, coarse, scheduling_resource_kind_plane)) : scheduling_resource{};
        plan.output({.function = "simulation_vorticity"}, shown(simulation_fluid_role_vorticity, scheduling_format_rgba16_float), {.resources = {next.velocity}, .records = {Record{end}}});
        plan.output({.function = "simulation_motion"},
            std::array{shown(simulation_fluid_role_motion, scheduling_format_rgba16_float), flat},
            {.resources = {next.velocity, stage.faces}, .records = {Record{end}}});
        const auto finer = std::pow(double{step.refinement}, static_cast<double>(std::ranges::count_if(coarse, [](std::uint32_t count) static { return count > 1U; })));
        std::ranges::for_each(std::views::repeat(last, empty ? 0 : 1), [&](const Driven& driven) {
            plan.output({.function = "simulation_measured", .grid = {coarse[0], coarse[1], coarse[2]}, .cut = scheduling_axis_flags_all, .weight = static_cast<float>(finer)},
                as_role(simulation_fluid_role_measures, buffer(simulation_measures * sizeof(float), true)),
                {.resources = {next.velocity, driven.acceleration, driven.loads, next.matter, next.pressure}, .records = {Record{end}}});
        });
        return plan;
    });
}

}

// --- [FIELDS]

extern "C" auto simulation_fluid_field_place(const simulation_fluid_step* step, simulation_quantity quantity, field_picture* volume) noexcept -> simulation_fluid_role {
    struct Row {
        simulation_fluid_role role;
        parameter_unit unit{parameter_unit_one};
        float scale{1.0F};
        float offset{};
        std::uint32_t first{};
        std::uint32_t lanes{1U};
        std::uint32_t weight{};
        std::uint32_t staggered{};
    };

    const auto whole = ended(*step);
    const auto length = static_cast<float>(step->interval / std::max(step->steps, 1U));
    const std::array<Row, simulation_quantities> rows{{
        {.role = simulation_fluid_role_velocity, .unit = parameter_unit_meter_per_second, .lanes = 3U, .staggered = 1U},
        {.role = simulation_fluid_role_pressure, .unit = parameter_unit_pascal, .scale = length > 0.0F ? whole.air.density / length : 0.0F},
        {.role = simulation_fluid_role_matter, .unit = parameter_unit_kelvin, .offset = whole.air.temperature},
        {.role = simulation_fluid_role_matter, .first = 1U},
        {.role = simulation_fluid_role_matter, .unit = parameter_unit_kilogram_per_cubic_meter, .first = 2U},
        {.role = simulation_fluid_role_matter, .first = 3U},
        {.role = simulation_fluid_role_burning, .unit = parameter_unit_kilogram_per_cubic_meter_second, .first = 1U},
        {.role = simulation_fluid_role_burning, .unit = parameter_unit_watt_per_cubic_meter, .scale = whole.numbers.fuel.heat, .first = 1U},
        {.role = simulation_fluid_role_color, .lanes = 3U, .weight = 4U},
        {.role = simulation_fluid_role_age, .unit = parameter_unit_second, .weight = 2U},
        {.role = simulation_fluid_role_faces, .first = 3U},
        {.role = simulation_fluid_role_vorticity, .unit = parameter_unit_per_second, .lanes = 4U},
        {.role = simulation_fluid_role_motion, .unit = parameter_unit_per_second, .first = 3U},
        {.role = simulation_fluid_role_motion, .unit = parameter_unit_meter_per_second, .lanes = 3U},
    }};
    const auto& [role, unit, scale, offset, first, lanes, weight, staggered] = rows[quantity];
    auto placed = simulation_domain_field(&step->domain, std::to_array(step->cells).data());
    placed.unit = unit;
    placed.scale = scale;
    placed.offset = offset;
    placed.first = first;
    placed.lanes = lanes;
    placed.weight = weight;
    placed.staggered = staggered;
    placed.time = static_cast<float>(step->time + step->interval);
    *volume = placed;
    return role;
}

// --- [PASS_ORDER]

extern "C" auto simulation_fluid_plan(const simulation_fluid_step* step, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*step, *request); }, storage, size, refusal);
}

extern "C" auto simulation_fluid_pictures_read(const simulation_fluid_step* step, field_picture_slot* slots, std::size_t count) noexcept -> std::size_t {
    return named([&] { return checked(*step).and_then([&] { return course_of(*step); }).transform([](const Course& course) static { return course.pictures; }); }, slots, count);
}

}
