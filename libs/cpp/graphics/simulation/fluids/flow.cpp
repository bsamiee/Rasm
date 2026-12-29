#include "flow.hxx"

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

#include "combustion.h"
#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "flow.h"
#include "graphics/effects/volumes/steam.h"
#include "graphics/imaging/potentials/multigrid.hxx"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/lowering.h"
#include "graphics/shading/fields/pictures.h"
#include "graphics/shading/weather.h"
#include "graphics/simulation/bodies.hxx"
#include "graphics/simulation/domain.h"
#include "graphics/simulation/domain.hxx"
#include "graphics/simulation/fields.h"
#include "graphics/simulation/fields.hxx"
#include "matter.h"
#include "poisson.hxx"
#include "recording.h"

namespace graphics::simulation {

namespace {

using data::outcomes::borrowed;
using imaging::Multigrid;
using scheduling::buffer;
using scheduling::constant;
using scheduling::each_row;
using scheduling::entry_within_limits;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::includes;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::Reads;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;
using scheduling::within_limits;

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
    Rows bodies;
    std::vector<field_picture_slot> pictures{};
};

struct Part {
    std::size_t first;
    std::size_t last;

    constexpr auto meets(const field_control& control) const -> bool { return control.offset < last && first < control.offset + control.lanes * sizeof(float); }
};

struct Region {
    std::array<std::uint32_t, 3> first;
    std::array<std::uint32_t, 3> cells;
};

struct State {
    Resource velocity{};
    Resource pressure{};
    Resource matter{};
    Resource air{};
    Resource color{};
    Resource age{};
    Resource origin{};
    Resource alternate{};
    Resource faces{};
    Resource walls{};
    Resource burning{};
    Resource motion{};
    Resource picture{};
    Resource vorticity{};
    Resource mixture{};
};

struct Pair {
    simulation_fluid_role role;
    Resource State::* part;
    bool wanted{true};
};

auto stored(simulation_fluid_role role, const std::array<std::uint32_t, 3>& coarse, const std::array<std::uint32_t, 3>& fine) -> scheduling_resource {
    const bool finer = std::ranges::contains(
        std::array{
            simulation_fluid_role_matter,
            simulation_fluid_role_color,
            simulation_fluid_role_age,
            simulation_fluid_role_origin,
            simulation_fluid_role_alternate,
            simulation_fluid_role_burning,
            simulation_fluid_role_mixture
        },
        role);
    const bool plane = role == simulation_fluid_role_picture;
    const bool alone = role == simulation_fluid_role_air;
    const auto format = role == simulation_fluid_role_mixture                                                 ? scheduling_format_rg32_float
                        : alone || role == simulation_fluid_role_pressure                                     ? scheduling_format_r32_float
                        : plane || role == simulation_fluid_role_age || role == simulation_fluid_role_burning ? scheduling_format_rg16_float
                                                                                                              : scheduling_format_rgba16_float;
    return grid_of(format, alone ? std::array{1U, 1U, 1U} : finer ? fine : coarse, plane ? scheduling_resource_kind_plane : scheduling_resource_kind_volume);
}

auto refined(std::array<std::uint32_t, 3> cells, std::uint32_t refinement) -> std::array<std::uint32_t, 3> {
    std::ranges::transform(cells, cells.begin(), [&](std::uint32_t count) { return count > 1U ? count * refinement : count; });
    return cells;
}

struct Stage {
    simulation_domain domain{};
    std::array<std::uint32_t, 3> coarse{};
    std::array<std::uint32_t, 3> fine{};
    Bound_pictures pictures;
    Resource faces{Resource::none};
    Resource walls{Resource::none};
    Resource skins{Resource::none};
    Resource burning{Resource::none};
    std::uint32_t cycles{};
    bool reflects{};
    bool curled{};
    bool varying_viscosity{};
};

struct Filled {
    Resource target;
    std::array<std::uint32_t, 3> cells;
    bool wanted;
    float value{};
};

struct Driven {
    Resource acceleration{};
    Resource loads{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SCENE]

auto sources_of(const simulation_fluid_scene& scene) -> std::span<const simulation_fluid_source> { return borrowed(scene.sources.first, scene.sources.count); }

auto bodies_of(const simulation_fluid_scene& scene) -> std::span<const simulation_body> { return borrowed(scene.bodies.first, scene.bodies.count); }

auto drives(const simulation_fluid_scene& scene, std::size_t list, Part part) -> bool {
    return std::ranges::any_of(borrowed(scene.follows.controls, scene.follows.control_count), [&](const field_control& control) { return control.rows == list && part.meets(control); });
}

auto tracks(const simulation_fluid_scene& scene, std::same_as<simulation_quantity> auto... quantities) -> bool { return (includes(scene.tracked, quantities) || ...); }

auto burns(const simulation_fluid_scene& scene) -> bool {
    return scene.fuel.rate > 0.0F || drives(scene, 0U, {.first = offsetof(simulation_fluid_scene, fuel.rate), .last = offsetof(simulation_fluid_scene, fuel.soot_yield)});
}

auto curls(const simulation_fluid_scene& scene) -> bool {
    return scene.fluid.confinement > 0.0F || drives(scene, 0U, {.first = offsetof(simulation_fluid_scene, fluid.confinement), .last = offsetof(simulation_fluid_scene, fluid.sharpness)});
}

auto walls_off(const simulation_fluid_scene& scene) -> bool {
    const auto closed = [](const simulation_body& body) static { return !(body.openness > 0.0F); };
    return std::ranges::any_of(bodies_of(scene), closed) || drives(scene, bodies_list, {.first = offsetof(simulation_body, openness), .last = offsetof(simulation_body, temperature)});
}

auto warms(const simulation_fluid_scene& scene) -> bool {
    const auto warm = [](const simulation_body& body) static { return body.warming > 0.0F; };
    return std::ranges::any_of(bodies_of(scene), warm) || drives(scene, bodies_list, {.first = offsetof(simulation_body, warming), .last = sizeof(simulation_body)});
}

auto dyes(const simulation_fluid_scene& scene) -> bool {
    const auto colorful = [](const simulation_fluid_source& source) static {
        const auto& color = source.matter.color;
        return (source.rates.smoke > 0.0F && (color.x != 1.0F || color.y != 1.0F || color.z != 1.0F)) || source.rates.color > 0.0F;
    };
    return tracks(scene, simulation_quantity_color) || std::ranges::any_of(sources_of(scene), colorful)
           || drives(scene, sources_list, {.first = offsetof(simulation_fluid_source, matter.color), .last = offsetof(simulation_fluid_source, rates)})
           || drives(scene, sources_list, {.first = offsetof(simulation_fluid_source, rates.color), .last = offsetof(simulation_fluid_source, supply)});
}

auto seals(const simulation_fluid_step& step) -> bool {
    return std::ranges::none_of(std::views::zip(step.cells, step.domain.lower, step.domain.upper), [](const auto& axis) static {
        const auto& [count, lower, upper] = axis;
        return count > 1U && (lower == simulation_side_open || upper == simulation_side_open);
    });
}

// --- [REFUSALS]

auto refused(const field_lowered& lowered) -> scheduling_refusal { return refusal_of("scene.follows.fields", lowered); }

auto divides(const simulation_fluid_step& step) -> std::expected<void, scheduling_refusal> {
    const simulation_domain counted{.size = {.x = static_cast<float>(step.cells[0]), .y = static_cast<float>(step.cells[1]), .z = static_cast<float>(step.cells[2])}};
    const auto longest = std::ranges::max(step.cells);
    return each_row(std::views::zip(step.cells, resolved(counted, 1.0F)), [](const auto& axis, std::uint32_t row) static {
        const auto& [count, fit] = axis;
        return within("cells", count, fit, fit, row);
    }).and_then([&] { return every(within_limits(step), within("refinement", step.refinement, 1U, std::uint32_t{simulation_most_side} / longest)); });
}

auto supplied(const simulation_fluid_scene& scene) -> std::expected<void, scheduling_refusal> {
    const auto lit = [&] { return every(within_limits(scene, scene.fuel), within("scene.air.oxygen", scene.air.oxygen, least_normal, 1.0)); };
    const auto place_of = [&](const field_control& control) {
        const auto inside = [&](std::size_t list, std::size_t count, std::size_t length) {
            return control.rows == list && control.row < count && control.offset + control.lanes * sizeof(float) <= length;
        };
        return inside(0U, 1U, offsetof(simulation_fluid_scene, tracked)) || inside(sources_list, scene.sources.count, sizeof(simulation_fluid_source))
               || inside(bodies_list, scene.bodies.count, sizeof(simulation_body));
    };
    return every(within_limits(scene, scene.fluid, scene.air, scene.elevation, scene.renewal, scene.vapor, scene.mixture),
        within("scene.vapor.undiluted", scene.vapor.undiluted, scene.vapor.temperature > 0.0F ? least_normal : 0.0, greatest_finite),
        burns(scene) ? lit() : std::expected<void, scheduling_refusal>{},
        within("scene.sources", scene.sources.count, 0U, +simulation_most_sources),
        within("scene.bodies", scene.bodies.count, 0U, +simulation_most_bodies))
        .and_then([&] {
            return each_row(sources_of(scene), [](const simulation_fluid_source& source, std::uint32_t row) static {
                return every(within("scene.sources.supply", source.supply, +simulation_supply_toward, +simulation_supply_total, row),
                    within("scene.sources.mouth.rim", source.mouth.rim, 0.0, greatest_finite, row),
                    within("scene.sources.mouth.unsteadiness", source.mouth.unsteadiness, 0.0, 1.0, row),
                    within("scene.sources.fraction", source.fraction, 0.0, 1.0, row),
                    within("scene.sources.replacement", source.replacement, 0.0, greatest_finite, row),
                    within("scene.sources.mouth.eddy", source.mouth.eddy, 0.0, greatest_finite, row));
            });
        })
        .and_then([&] {
            const auto levels = borrowed(scene.levels.first, scene.levels.count);
            return each_row(levels, [&](const shading_weather_level& level, std::uint32_t row) {
                return every(entry_within_limits<&simulation_fluid_scene::levels>(level, row),
                    within("scene.levels.height", level.height, row > 1U ? double{levels[row - 2U].height} : -greatest_finite, greatest_finite, row));
            });
        })
        .and_then([&] {
            return each_row(borrowed(scene.follows.controls, scene.follows.control_count),
                [&](const field_control& control, std::uint32_t row) { return within("scene.follows.controls", place_of(control) ? 1.0 : 0.0, 1.0, 1.0, row); });
        });
}

auto checked(const simulation_fluid_step& step) -> std::expected<void, scheduling_refusal> {
    return bounded(step.domain, step.cells).and_then([&] { return divides(step); }).and_then([&] { return supplied(*step.scene); }).and_then([&] {
        const auto line = longest_line(step.domain, std::to_array(step.cells));
        const bool direct = !walls_off(*step.scene) && line > 0U && line <= pressure_longest_line;
        return every(within("even", step.even, 0U, direct ? 1U : 0U), within("scheme", step.scheme, +simulation_scheme_projection, +simulation_scheme_reflection));
    });
}

// --- [LOWERING]

constexpr auto meeting = [](std::same_as<Part> auto... parts) static { return [=](const field_control& control) { return (parts.meets(control) || ...); }; };

constexpr auto holds_everywhere = meeting(Part{.first = offsetof(simulation_fluid_scene, fluid.wind), .last = offsetof(simulation_fluid_scene, fluid.drag)},
    Part{.first = offsetof(simulation_fluid_scene, fluid.diffusivity), .last = offsetof(simulation_fluid_scene, fluid.confinement)},
    Part{.first = offsetof(simulation_fluid_scene, fluid.sharpness), .last = offsetof(simulation_fluid_scene, fuel)},
    Part{.first = offsetof(simulation_fluid_scene, fuel.weight), .last = offsetof(simulation_fluid_scene, tracked)});

constexpr auto feeds_fire = meeting(Part{.first = offsetof(simulation_fluid_scene, fuel), .last = offsetof(simulation_fluid_scene, air)});

constexpr auto fades = meeting(Part{.first = offsetof(simulation_fluid_scene, fluid.fading), .last = offsetof(simulation_fluid_scene, fluid.viscosity)});

auto chosen(std::span<const field_control> controls, auto taken) -> std::vector<field_control> { return controls | std::views::filter(taken) | std::ranges::to<std::vector>(); }

auto gives(const simulation_fluid_source& source, std::span<const field_control> controls) -> bool {
    constexpr Part rates{.first = offsetof(simulation_fluid_source, rates), .last = offsetof(simulation_fluid_source, supply)};
    const auto stated = std::bit_cast<std::array<float, sizeof(simulation_matter_rates) / sizeof(float)>>(source.rates);
    constexpr Part replacing{.first = offsetof(simulation_fluid_source, replacement), .last = sizeof(simulation_fluid_source)};
    return source.replacement > 0.0F || std::ranges::any_of(controls, meeting(replacing)) || std::ranges::any_of(stated, [](float rate) static { return rate > 0.0F; })
           || std::ranges::any_of(controls, meeting(rates));
}

auto pushes(const simulation_fluid_source& source, std::span<const field_control> controls) -> bool {
    constexpr Part push{.first = offsetof(simulation_fluid_source, push), .last = offsetof(simulation_fluid_source, active)};
    return source.push > 0.0F || source.expansion > 0.0F || std::hypot(source.force.x, source.force.y, source.force.z) > 0.0F || std::ranges::any_of(controls, meeting(push));
}

auto reached(const simulation_shape& stated, std::span<const field_control> controls) -> simulation_shape {
    constexpr auto everywhere = std::numeric_limits<float>::infinity();
    const bool moves = std::ranges::any_of(controls, meeting(Part{.first = offsetof(simulation_shape, radius), .last = sizeof(simulation_shape)}));
    return moves ? simulation_shape{.extent = {.x = everywhere, .y = everywhere, .z = everywhere}} : stated;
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
            held.totals.append_range(std::views::repeat(reached(rows.at<simulation_fluid_feed>(first).source.shape, own), counted ? 1 : 0));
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
    const auto numbers_in = [](const Listed& list) static { return list.rows.at<simulation_fluid_numbers>(0U); };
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

auto course_of(const simulation_fluid_step& step) -> std::expected<Course, scheduling_refusal> {
    const auto& scene = *step.scene;
    const auto steps = step.interval > 0.0 ? step.steps : 0U;
    const auto length = step.interval / step.steps;
    return data::outcomes::traverse(std::views::indices(steps), [&](std::uint32_t at) { return lowered_at(scene, {.time = step.time + at * length, .interval = length}); })
        .and_then([&](std::vector<Lowered> divided) {
            return bodies_at(scene, {.time = step.time, .interval = step.interval}).transform_error(refused).transform([&](Rows bodies) {
                Course course{.steps = std::move(divided), .bodies = std::move(bodies)};
                course.pictures = std::ranges::fold_left(course.steps, pictures_in(course.bodies), [](std::vector<field_picture_slot> known, const Lowered& given) static {
                    return pictures_in(given.forces.rows, pictures_in(given.matter.rows, std::move(known)));
                });
                return course;
            });
        })
        .and_then([](Course course) static { return within("scene.follows.fields", course.pictures.size(), 0U, +simulation_fluid_picture_limit).transform([&] { return std::move(course); }); });
}

auto ended(const simulation_fluid_step& step) noexcept -> Whole {
    const auto& scene = *step.scene;
    const auto length = step.interval / std::max(step.steps, 1U);
    const auto lowered = [&] {
        return whole_at(scene, {.time = step.time + step.interval - length, .interval = length}).transform_error([](const scheduling_refusal&) static {
            return scheduling::Failure{.cause = scheduling::Cause::invalid};
        });
    };
    return scheduling::contain(lowered).value_or(Whole{.numbers = {.fluid = scene.fluid, .fuel = scene.fuel}, .air = scene.air});
}

// --- [REGIONS]

auto covered(const simulation_domain& domain, const std::array<std::uint32_t, 3>& cells, std::span<const simulation_shape> shapes) -> Region {
    const std::array origin{domain.origin.x, domain.origin.y, domain.origin.z};
    const auto spacing = spacing_of(domain, cells);
    const auto rim = narrowest(domain, cells);
    Region region{};
    std::ranges::for_each(std::views::indices(3UZ), [&](std::size_t axis) {
        const auto place = [&](float point) { return std::fmin(std::fmax((point - origin[axis]) / spacing[axis], 0.0F), static_cast<float>(cells[axis])); };
        const auto ends = [&](const simulation_shape& shape) {
            const std::array sides{shape.extent.x, shape.extent.y, shape.extent.z};
            const std::array center{shape.center.x, shape.center.y, shape.center.z};
            const bool turned = std::hypot(shape.turn.x, shape.turn.y, shape.turn.z) > 0.0F;
            const auto wide = std::fmax(turned ? std::hypot(sides[0], sides[1], sides[2]) : sides[axis], rim) + rim;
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

// --- [BLOCKS]

constexpr std::uint32_t block_side = simulation_block_side;

auto blocks_of(std::array<std::uint32_t, 3> cells) -> std::array<std::uint32_t, 3> {
    std::ranges::transform(cells, cells.begin(), [](std::uint32_t side) static { return (side + block_side - 1U) / block_side; });
    return cells;
}

auto joined(std::vector<Region> boxes, std::size_t axis) -> std::vector<Region> {
    const auto key = [&](const Region& box) {
        const auto width = (axis + 1U) % 3U;
        const auto height = (axis + 2U) % 3U;
        return std::array{box.first[width], box.first[height], box.cells[width], box.cells[height]};
    };
    std::ranges::sort(boxes, {}, [&](const Region& box) { return std::pair{key(box), box.first[axis]}; });
    const auto beside = [&](const Region& left, const Region& right) { return key(left) == key(right) && left.first[axis] + left.cells[axis] == right.first[axis]; };
    return boxes | std::views::chunk_by(beside) | std::views::transform([&](const auto& row) {
        auto cells = row.front().cells;
        cells[axis] = row.back().first[axis] + row.back().cells[axis] - row.front().first[axis];
        return Region{.first = row.front().first, .cells = cells};
    }) | std::ranges::to<std::vector>();
}

auto awake(const simulation_fluid_step& step, const std::array<std::uint32_t, 3>& blocks, std::size_t count) -> std::vector<Region> {
    const auto& scene = *step.scene;
    const auto cells = std::to_array(step.cells);
    const auto order = [&](const auto& at) { return at[0] + blocks[0] * (at[1] + blocks[1] * at[2]); };
    const auto block = [&](std::uint32_t index) { return std::array{index % blocks[0], index / blocks[0] % blocks[1], index / blocks[0] / blocks[1]}; };
    std::vector<std::uint8_t> active(count);
    const auto earlier = borrowed(step.awake, count);
    std::ranges::transform(earlier, active.begin(), [](std::uint32_t word) static { return static_cast<std::uint8_t>(word != 0U); });
    const auto mark = [&](const auto& objects, std::size_t list) {
        std::ranges::for_each(std::views::enumerate(objects), [&](const auto& entry) {
            const auto& [index, object] = entry;
            const auto shape = reached(object.shape, controls_of(scene.follows, list, static_cast<std::size_t>(index)));
            const auto box = covered(step.domain, cells, std::span{&shape, 1UZ});
            const auto span = [&](std::size_t axis) { return std::views::iota(box.first[axis] / block_side, (box.first[axis] + box.cells[axis] + block_side - 1U) / block_side); };
            const auto across = span(0U);
            std::ranges::for_each(span(2U), [&](std::uint32_t z) {
                std::ranges::for_each(span(1U), [&](std::uint32_t y) {
                    const auto first = order(std::array{box.first[0] / block_side, y, z});
                    std::ranges::fill(std::span{active}.subspan(first, across.size()), std::uint8_t{1U});
                });
            });
        });
    };
    mark(sources_of(scene), sources_list);
    mark(bodies_of(scene), bodies_list);
    const auto offsets = std::views::iota(-1, 2);
    const auto live = [&](std::uint32_t index) {
        const auto at = block(index);
        const auto near = [&](std::size_t axis, int delta) {
            const auto side = blocks[axis];
            const bool wraps = std::span{step.domain.lower}[axis] == simulation_side_periodic;
            const auto shifted = at[axis] + static_cast<std::uint32_t>(delta + 1) + side - 1U;
            return wraps ? shifted % side : std::clamp(shifted, side, 2U * side - 1U) - side;
        };
        return std::ranges::any_of(offsets, [&](int z) {
            return std::ranges::any_of(offsets, [&](int y) { return std::ranges::any_of(offsets, [&](int x) { return active[order(std::array{near(0U, x), near(1U, y), near(2U, z)})] != 0U; }); });
        });
    };
    const auto box = [&](std::uint32_t index) {
        Region region{};
        std::ranges::transform(block(index), region.first.begin(), [](auto at) static { return at * block_side; });
        std::ranges::transform(cells, region.first, region.cells.begin(), [](auto size, auto start) static { return std::min(block_side, size - start); });
        return region;
    };
    auto occupied = std::views::indices(static_cast<std::uint32_t>(count)) | std::views::filter(live) | std::views::transform(box) | std::ranges::to<std::vector>();
    return occupied.size() == count ? std::vector<Region>{} : occupied.empty() ? std::vector{box(0U)} : std::ranges::fold_left(std::views::indices(3UZ), std::move(occupied), joined);
}

auto confined(Plan& plan, const std::array<std::uint32_t, 3>& cells, std::span<const Region> boxes, std::uint32_t scale) -> void {
    const auto scaled = [&](std::array<std::uint32_t, 3> size) {
        std::ranges::transform(size, cells, size.begin(), [&](auto side, auto count) { return count > 1U ? side * scale : side; });
        return size;
    };
    const auto divided = [&](std::uint32_t stride) {
        auto extent = scaled(cells);
        extent[0] = (extent[0] + stride - 1U) / stride;
        const auto mapped = [&](const Region& box) {
            const auto start = scaled(box.first);
            const auto size = scaled(box.cells);
            return scheduling_region{.origin = {start[0] / stride, start[1], start[2]}, .extent = {(size[0] + stride - 1U) / stride, size[1], size[2]}};
        };
        plan.confine(extent, boxes | std::views::transform(mapped) | std::ranges::to<std::vector>());
    };
    divided(1U);
    divided(2U);
}

// --- [PASSES]

auto fed(const Stage& stage, simulation_fluid_frame frame, const Rows& rows, std::vector<Resource> resources) -> Reads {
    frame.sources = rows.count - 1U;
    return {
        .resources = std::move(resources),
        .records = {Record{frame}, Record{rows.bytes}},
        .constants = {constant(simulation_constant_followed, rows.follows ? 1U : 0U)},
        .handles = stage.pictures.handles(rows, 1U)
    };
}

auto pressed(Plan& plan, const Stage& stage, const simulation_fluid_frame& frame, Resource loads, const Multigrid::Equation& equation, Resource guess) -> void {
    const auto weights = plan.scratch(grid_of(scheduling_format_rgba32_float, stage.coarse));
    run(plan, "simulation_weights", stage.coarse, {weights, guess != Resource::none ? equation.solution : Resource::none}, {.resources = {loads, stage.faces, guess}, .records = {Record{frame}}});
    const Multigrid grid{plan, box_of(stage.domain), {.cells = stage.coarse, .kind = scheduling_resource_kind_volume, .faces = weights}};
    frame.sealed != 0U ? grid.solve(plan, equation, stage.cycles) : grid.steer(plan, equation, stage.cycles);
}

auto spread(Plan& plan, const Stage& stage, const simulation_fluid_frame& frame, const State& into) -> void {
    const auto made = [&](bool wanted = true) { return wanted ? plan.scratch(grid_of(scheduling_format_rgba32_float, stage.fine)) : Resource::none; };
    const auto prepared = [&](bool wanted) { return Multigrid::Equation{.solution = made(wanted), .source = made(wanted)}; };
    const auto matter = prepared(true);
    const auto stain = prepared(into.color != Resource::none || into.age != Resource::none);
    const auto origin = prepared(into.origin != Resource::none);
    const auto alternate = prepared(into.alternate != Resource::none);
    const Multigrid::Level fine{.cells = stage.fine, .kind = scheduling_resource_kind_volume, .faces = made(), .drains = made(), .format = scheduling_format_rgba32_float};
    run(plan,
        "simulation_diffusion",
        stage.fine,
        {matter.solution, matter.source, stain.solution, stain.source, origin.solution, origin.source, alternate.solution, alternate.source, fine.faces, fine.drains},
        {.resources = {into.matter, into.color, into.age, into.origin, into.alternate, stage.faces}, .records = {Record{frame}}});
    const auto reach = std::sqrt(frame.interval * frame.numbers.fluid.diffusivity);
    const Multigrid grid{plan, box_of(stage.domain), fine, reach};
    std::ranges::for_each(std::array{matter, stain, origin, alternate} | std::views::filter([](const Multigrid::Equation& row) static { return row.solution != Resource::none; }),
        [&](const Multigrid::Equation& equation) { grid.solve(plan, equation, stage.cycles); });
    run(plan,
        "simulation_diffused",
        stage.fine,
        {into.matter, into.color, into.age, into.origin, into.alternate},
        {.resources = {matter.solution, stain.solution, origin.solution, alternate.solution, fine.drains}, .records = {Record{frame}}});
}

auto divided(Plan& plan, const Stage& stage, const Lowered& given, const simulation_fluid_frame& frame, const State& from, const State& into) -> Driven {
    const auto& coarse = stage.coarse;
    const auto& fine = stage.fine;
    const auto made = [&](scheduling_format format, const std::array<std::uint32_t, 3>& cells, bool wanted = true) { return wanted ? plan.scratch(grid_of(format, cells)) : Resource::none; };
    const auto alone = [&](std::vector<Resource> resources) { return Reads{.resources = std::move(resources), .records = {Record{frame}}}; };
    const auto count_of = [](const std::array<std::uint32_t, 3>& cells) static { return static_cast<double>(cells[0]) * cells[1] * cells[2]; };
    const auto& [matter_rows, totals] = given.matter;
    const auto& force_rows = given.forces.rows;
    const auto balance = plan.scratch(buffer(sizeof(simulation_balance), true));
    const auto parts = plan.scratch(buffer(std::max(totals.size(), 1UZ) * sizeof(simulation_fluid_part), true));

    // --- [MATTER]

    const bool mixed = into.mixture != Resource::none;
    const State draft{
        .matter = made(scheduling_format_rgba16_float, fine),
        .color = made(scheduling_format_rgba16_float, fine, into.color != Resource::none),
        .age = made(scheduling_format_rg16_float, fine, into.age != Resource::none),
        .origin = made(scheduling_format_rgba16_float, fine, into.origin != Resource::none),
        .alternate = made(scheduling_format_rgba16_float, fine, into.alternate != Resource::none),
        .mixture = made(scheduling_format_rg32_float, fine, mixed)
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
        {draft.matter, draft.color, draft.age, draft.origin, draft.alternate, stage.burning},
        fed(stage, frame, matter_rows, {from.matter, from.color, from.age, from.origin, from.alternate, stage.faces, stage.skins, from.faces, from.velocity, from.air, parts}),
        matter_rows.count);
    run(plan, "simulation_mixture_feed", fine, {draft.mixture}, fed(stage, frame, matter_rows, {from.mixture, stage.faces}), matter_rows.count);
    const auto& climb = frame.outside.climb;
    const bool layered = climb.x != 0.0F || climb.y != 0.0F || climb.z != 0.0F;
    const auto loads = made(mixed ? scheduling_format_rgba32_float : layered ? scheduling_format_rgba16_float : scheduling_format_rg16_float, coarse);
    constexpr std::array curve{volume_steam_steps + 1U, 1U, 1U};
    const auto heat = made(scheduling_format_r32_float, curve, frame.vapor.temperature > 0.0F);
    std::ranges::for_each(std::views::repeat(heat, heat == Resource::none ? 0 : 1), [&](Resource output) { run(plan, "simulation_condensation", curve, {output}, alone({})); });
    run(plan, "simulation_matter_weigh", coarse, {loads}, alone({draft.matter, stage.burning, heat, draft.mixture}), count_of(fine) / count_of(coarse));

    // --- [FORCES]

    const auto skin = made(scheduling_format_rgba32_float, coarse, frame.mixture.density > 0.0F && frame.mixture.tension > 0.0F);
    run(plan, "simulation_mixture_skin", coarse, {skin}, alone({loads, stage.faces, draft.matter}));
    const auto curl = made(scheduling_format_rgba16_float, coarse, stage.curled);
    run(plan, "simulation_motion", coarse, {Resource::none, Resource::none, curl}, alone({from.velocity}));
    const auto acceleration = made(scheduling_format_rgba16_float, coarse);
    run(plan, "simulation_forces", coarse, {acceleration, balance}, fed(stage, frame, force_rows, {from.velocity, curl, loads, stage.faces}), force_rows.count);
    // --- [ADVECTION_AND_PROJECTION]

    const auto project = [&](Resource velocity, Resource path, Resource output, Resource reflected, Resource pressure, Resource guess, Resource provisional) {
        auto step = frame;
        step.interval *= stage.reflects ? 0.5F : 1.0F;
        const auto predicted = made(scheduling_format_rgba16_float, coarse);
        run(plan, "simulation_velocity_predict", coarse, {predicted}, {.resources = {velocity, stage.faces, path}, .records = {Record{step}}});
        const float viscosity = step.numbers.fluid.viscosity;
        const bool viscous = stage.varying_viscosity || viscosity > 0.0F;
        const auto source = made(scheduling_format_rgba32_float, coarse, viscous);
        const auto drains = made(scheduling_format_rgba32_float, coarse, viscous);
        run(plan, "simulation_velocity", coarse, {provisional, source, drains}, fed(stage, step, force_rows, {velocity, stage.faces, predicted, acceleration, loads, stage.walls, path, skin}));
        const auto reach = stage.varying_viscosity ? std::numeric_limits<float>::infinity() : std::sqrt(step.interval * viscosity);
        std::ranges::for_each(std::views::repeat(reach, viscous ? 1 : 0), [&](float distance) {
            const Multigrid::Level level{.cells = coarse, .kind = scheduling_resource_kind_volume, .drains = drains, .format = scheduling_format_rgba32_float};
            Multigrid{plan, box_of(stage.domain, simulation_side_closed), level, distance}.solve(plan, {.solution = provisional, .source = source}, stage.cycles);
        });
        const Multigrid::Equation equation{.solution = pressure, .source = made(scheduling_format_r32_float, coarse)};
        run(plan, "simulation_divergence", coarse, {equation.source}, alone({provisional, stage.faces, stage.walls, acceleration, balance}));
        frame.even != 0U ? solve_spectrally(plan, stage.domain, coarse, equation) : pressed(plan, stage, frame, loads, equation, guess);
        run(plan, "simulation_project", coarse, {output, reflected}, alone({provisional, pressure, loads, stage.faces, stage.walls}));
    };
    const auto reflected = made(scheduling_format_rgba16_float, coarse, stage.reflects);
    const auto middle = made(scheduling_format_rgba16_float, coarse, stage.reflects);
    const auto final_pressure = stage.reflects ? made(scheduling_format_r32_float, coarse) : into.pressure;
    const auto provisional = made(scheduling_format_rgba32_float, coarse);
    const auto reflected_step = [&] {
        project(from.velocity, from.velocity, middle, reflected, into.pressure, from.pressure, made(scheduling_format_rgba32_float, coarse));
        project(reflected, middle, into.velocity, Resource::none, final_pressure, into.pressure, provisional);
    };
    stage.reflects ? reflected_step() : project(from.velocity, from.velocity, into.velocity, Resource::none, into.pressure, from.pressure, provisional);

    // --- [TRANSPORT]

    const auto slopes = std::views::zip_transform([](float side, std::uint32_t count) static { return count > 1U ? 1.0F / (side * side) : 0.0F; }, spacing_of(stage.domain, fine), fine);
    const bool implicit = frame.interval * frame.numbers.fluid.diffusivity * std::ranges::fold_left(slopes, 0.0F, std::plus{}) >= 0.25F * static_cast<float>(frame.parts);
    auto transport = frame;
    transport.numbers.fluid.diffusivity = implicit ? 0.0F : frame.numbers.fluid.diffusivity;
    const auto drained = made(scheduling_format_r32_float, fine);
    run(plan, "simulation_matter_drain", fine, {drained}, {.resources = {into.velocity, stage.faces, provisional, final_pressure, loads}, .records = {Record{transport}}}, 6.0);
    const auto limits = made(scheduling_format_rgba32_float, fine, mixed);
    const auto corrections = made(scheduling_format_rgba32_float, fine, mixed);
    std::ranges::for_each(std::views::indices(frame.parts), [&](std::uint32_t part) {
        const auto& held = part % 2U == 0U ? draft : into;
        const auto& next = part % 2U == 0U ? into : draft;
        auto carried = transport;
        carried.part = part;
        run(plan,
            "simulation_mixture_flux",
            fine,
            {limits, corrections},
            {.resources = {held.mixture, into.velocity, stage.faces, provisional, final_pressure, loads, drained}, .records = {Record{carried}}});
        run(plan, "simulation_mixture_carry", fine, {next.mixture}, {.resources = {limits, corrections}, .records = {Record{carried}}});
        const bool stained = into.color != Resource::none || into.age != Resource::none || into.origin != Resource::none;
        run(plan,
            "simulation_matter_carry",
            fine,
            {next.matter, next.color, next.age, next.origin, next.alternate},
            {.resources = {held.matter, held.color, held.age, held.origin, held.alternate, into.velocity, stage.faces, drained, provisional, final_pressure, loads, stage.burning},
                .records = {Record{carried}}},
            stained ? 12.0 : 6.0);
    });
    std::ranges::for_each(std::views::repeat(into, implicit ? 1 : 0), [&](const State& target) { spread(plan, stage, frame, target); });
    std::ranges::for_each(std::views::repeat(final_pressure, stage.reflects ? 1 : 0),
        [&](Resource correction) { run(plan, "simulation_pressure_impulse", coarse, {into.pressure}, {.resources = {correction}}, 1.0, scheduling_access_updated); });
    return {.acceleration = acceleration, .loads = loads};
}

auto planned(const simulation_fluid_step& step, scheduling_request request) -> std::expected<Plan, scheduling_refusal> {
    return checked(step).and_then([&] { return course_of(step); }).transform([&](const Course& course) {
        const auto& scene = *step.scene;
        const auto coarse = std::to_array(step.cells);
        const auto fine = refined(coarse, step.refinement);
        request.wanted |= std::uint64_t{1} << static_cast<unsigned>(simulation_fluid_role_matter);
        Plan plan{request, simulation_fluid_role_matter};
        const auto blocks = blocks_of(coarse);
        const auto block_count = step.sleep > 0.0F ? std::ranges::fold_left(blocks, 1UZ, std::multiplies{}) : 0UZ;
        const auto wind = scene.fluid.wind;
        const bool global = scene.levels.count != 0U || std::hypot(wind.x, wind.y, wind.z) > 0.0F
                            || drives(scene, 0U, {.first = offsetof(simulation_fluid_scene, fluid.wind), .last = offsetof(simulation_fluid_scene, fluid.drag)});

        // --- [STATE]

        constexpr std::array<std::uint32_t, 3> single{1U, 1U, 1U};
        const bool walled = !bodies_of(scene).empty();
        const bool travels =
            tracks(scene, simulation_quantity_origin, simulation_quantity_alternate) || includes(request.kept, simulation_fluid_role_origin) || includes(request.kept, simulation_fluid_role_alternate);
        const bool moves = tracks(scene, simulation_quantity_motion, simulation_quantity_divergence);
        const bool burning = burns(scene) || tracks(scene, simulation_quantity_burning, simulation_quantity_heat);
        const std::array pairs{
            Pair{.role = simulation_fluid_role_velocity, .part = &State::velocity},
            Pair{.role = simulation_fluid_role_pressure, .part = &State::pressure},
            Pair{.role = simulation_fluid_role_matter, .part = &State::matter},
            Pair{.role = simulation_fluid_role_air, .part = &State::air},
            Pair{.role = simulation_fluid_role_color, .part = &State::color, .wanted = dyes(scene)},
            Pair{.role = simulation_fluid_role_age, .part = &State::age, .wanted = tracks(scene, simulation_quantity_age)},
            Pair{.role = simulation_fluid_role_origin, .part = &State::origin, .wanted = travels},
            Pair{.role = simulation_fluid_role_alternate, .part = &State::alternate, .wanted = travels},
            Pair{.role = simulation_fluid_role_faces, .part = &State::faces, .wanted = walled},
            Pair{.role = simulation_fluid_role_walls, .part = &State::walls, .wanted = walled || includes(request.kept, simulation_fluid_role_faces)},
            Pair{.role = simulation_fluid_role_burning, .part = &State::burning, .wanted = burning},
            Pair{.role = simulation_fluid_role_motion, .part = &State::motion, .wanted = moves},
            Pair{.role = simulation_fluid_role_picture, .part = &State::picture, .wanted = moves && coarse[2] == 1U},
            Pair{.role = simulation_fluid_role_mixture, .part = &State::mixture, .wanted = scene.mixture.density > 0.0F || tracks(scene, simulation_quantity_mixture, simulation_quantity_skin)},
            Pair{.role = simulation_fluid_role_vorticity, .part = &State::vorticity, .wanted = tracks(scene, simulation_quantity_vorticity)}
        };
        State held{};
        State next{};
        std::ranges::for_each(pairs | std::views::filter([&](const Pair& pair) { return pair.wanted || includes(request.kept, pair.role); }), [&](const Pair& pair) {
            auto content = stored(pair.role, coarse, fine);
            content.role = pair.role;
            const auto [before, after] = plan.kept(pair.role, content);
            held.*pair.part = before;
            next.*pair.part = after;
        });
        const bool empty = course.steps.empty();
        const bool starts = empty || std::ranges::contains(std::array{held.velocity, held.pressure, held.matter}, Resource::none);
        const bool sparse = block_count > 1U && coarse[2] > 1U && step.even == 0U && !global && (starts || step.awake != nullptr);
        const auto boxes = sparse ? awake(step, blocks, block_count) : std::vector<Region>{};
        const std::array scales{1U, step.refinement};
        std::ranges::for_each(std::span{scales}.first(boxes.empty() ? 0UZ : fine == coarse ? 1UZ : 2UZ), [&](std::uint32_t scale) { confined(plan, coarse, boxes, scale); });
        const State blank{.velocity = next.velocity, .matter = next.matter};
        const State onward{.velocity = next.velocity, .matter = next.matter, .color = next.color, .age = next.age, .origin = next.origin, .alternate = next.alternate, .mixture = next.mixture};

        // --- [RECORDS]

        const auto frames = step.interval > 0.0 ? std::fmod(std::round(step.time / step.interval), 0x1p32) : 0.0;
        const auto first_turn = static_cast<std::uint32_t>(frames) * step.steps;
        const auto stated = [&](const Whole& whole, double time, double interval) {
            const double period = scene.renewal > 0.0F ? double{scene.renewal} : 1.0;
            auto moment = scene;
            moment.fluid = whole.numbers.fluid;
            moment.air = whole.air;
            return simulation_fluid_frame{
                .domain = step.domain,
                .numbers = whole.numbers,
                .air = whole.air,
                .outside = column_of(moment, step.domain),
                .time = static_cast<float>(time),
                .interval = static_cast<float>(interval),
                .even = step.even,
                .sealed = boxes.empty() && seals(step) ? 1U : 0U,
                .parts = step.parts | 1U,
                .turn = first_turn,
                .elapsed = {static_cast<float>(std::fmod(time + interval, period)), static_cast<float>(std::fmod(time + interval + 0.5 * period, period))},
                .vapor = scene.vapor,
                .mixture = scene.mixture,
                .sleep = step.sleep
            };
        };

        // --- [SURROUNDINGS]

        const auto end = empty ? ended(step) : course.steps.back().whole;
        const Stage stage{
            .domain = step.domain,
            .coarse = coarse,
            .fine = fine,
            .pictures = {plan, simulation_fluid_role_pictures, course.pictures},
            .faces = next.faces,
            .walls = next.walls,
            .skins = next.faces != Resource::none && warms(scene) ? plan.scratch(grid_of(scheduling_format_rgba16_float, coarse)) : Resource::none,
            .burning = next.burning != Resource::none ? next.burning : plan.scratch(grid_of(scheduling_format_rg16_float, fine)),
            .cycles = step.cycles,
            .reflects = step.scheme == simulation_scheme_reflection,
            .curled = curls(scene),
            .varying_viscosity = scene.mixture.viscosity > 0.0F || scene.mixture.shear > 0.0F
                                 || drives(scene, 0U, {.first = offsetof(simulation_fluid_scene, fluid.viscosity), .last = offsetof(simulation_fluid_scene, fluid.diffusivity)})
        };
        stand(plan,
            {.domain = step.domain, .cells = coarse, .moment = {.time = step.time, .interval = step.interval}, .bodies = course.bodies},
            stage.pictures,
            {.faces = stage.faces, .moving = stage.walls, .skins = stage.skins});
        const std::array filled{
            Filled{.target = next.velocity, .cells = coarse, .wanted = starts},
            Filled{.target = next.pressure, .cells = coarse, .wanted = starts},
            Filled{.target = next.air, .cells = single, .wanted = true, .value = end.air.temperature},
            Filled{.target = next.color, .cells = fine, .wanted = empty},
            Filled{.target = next.age, .cells = fine, .wanted = empty},
            Filled{.target = next.origin, .cells = fine, .wanted = empty},
            Filled{.target = next.alternate, .cells = fine, .wanted = empty},
            Filled{.target = next.mixture, .cells = fine, .wanted = empty},
            Filled{.target = stage.burning, .cells = fine, .wanted = empty}
        };
        std::ranges::for_each(filled | std::views::filter(&Filled::wanted),
            [&](const Filled& entry) { run(plan, "simulation_fill", entry.cells, {entry.target}, {.records = {Record{packed_float4{entry.value, 0.0F, 0.0F, 0.0F}}}}); });

        // --- [STEPS]

        const auto length = step.interval / step.steps;
        const auto& begun = empty ? end : course.steps.front().whole;
        run(plan, "simulation_matter_rest", fine, {starts ? next.matter : Resource::none}, {.records = {Record{stated(begun, step.time, length)}}});
        const auto last = std::ranges::fold_left(std::views::enumerate(course.steps), Driven{}, [&](const Driven&, const auto& entry) {
            const auto& [index, given] = entry;
            const auto at = static_cast<std::uint32_t>(index);
            auto frame = stated(given.whole, step.time + at * length, length);
            frame.rebased = at > 0U ? course.steps[at - 1U].whole.air.temperature - given.whole.air.temperature : 0.0F;
            frame.turn += at;
            return divided(plan, stage, given, frame, at > 0U ? onward : starts ? blank : held, next);
        });

        // --- [READINGS]

        const Record reading{stated(end, step.time + step.interval, step.interval)};
        run(plan, "simulation_motion", coarse, {next.motion, next.picture, next.vorticity}, {.resources = {next.velocity, stage.faces}, .records = {reading}});
        const auto finer = std::pow(static_cast<double>(step.refinement), static_cast<double>(std::ranges::count_if(coarse, [](std::uint32_t count) static { return count > 1U; })));
        std::ranges::for_each(std::views::repeat(last, empty ? 0 : 1), [&](const Driven& driven) {
            run(plan,
                "simulation_measured",
                coarse,
                {plan.result(simulation_fluid_role_measures, buffer((simulation_measure_count + block_count) * sizeof(float), true))},
                {.resources = {next.velocity, driven.acceleration, driven.loads, next.matter, next.pressure, next.mixture}, .records = {reading}},
                finer);
        });
        return plan;
    });
}

}

// --- [AIR]

auto column_of(const simulation_fluid_scene& scene, const simulation_domain& domain) -> simulation_air_column {
    constexpr auto lanes = [](packed_float3 held) static { return simd_make_float3(held.x, held.y, held.z); };
    constexpr auto steps = static_cast<float>(simulation_air_steps);
    const auto levels = borrowed(scene.levels.first, scene.levels.count);
    const auto wind = lanes(scene.fluid.wind);
    const auto pull = lanes(scene.fluid.gravity);
    const auto strength = simd_length(pull);
    const auto up = strength > 0.0F ? -pull / strength : simd_make_float3(0.0F, 1.0F, 0.0F);
    const auto level_way = simd_make_float3(1.0F, 0.0F, 0.0F) - up.x * up;
    const auto aside = simd_length(level_way) > 0.0F ? level_way / simd_length(level_way) : simd_make_float3(0.0F, -1.0F, 0.0F);
    const auto away = simd_cross(aside, up);
    const auto size = lanes(domain.size);
    const auto lowest = simd_dot(up, lanes(domain.origin)) + simd_dot(simd_min(up, simd_make_float3(0.0F, 0.0F, 0.0F)), size);
    const auto rate = steps / simd_dot(simd_abs(up), size);
    const auto cooling = scene.air.expansion > 0.0F ? 0.0F : strength / shading_weather_air_heat_capacity;
    const auto met = [&](std::size_t step) {
        const auto& ground = levels.front();
        const auto level = shading_weather_level_at(levels.data(), scene.levels.count, ground.height + scene.elevation + static_cast<float>(step) / rate);
        const auto blown = wind + level.wind.x * aside + level.wind.y * up + level.wind.z * away;
        return packed_float4{blown.x, blown.y, blown.z, level.temperature + cooling * (level.height - ground.height) - scene.air.temperature};
    };
    simulation_air_column column{};
    std::ranges::fill(column.steps, packed_float4{wind.x, wind.y, wind.z, 0.0F});
    std::ranges::transform(std::views::indices(levels.empty() ? 0UZ : std::size(column.steps)), std::begin(column.steps), met);
    column.climb = levels.empty() ? packed_float4{} : packed_float4{rate * up.x, rate * up.y, rate * up.z, -rate * lowest};
    return column;
}

// --- [FIELDS]

auto conditions_of(const simulation_fluid_step& step) noexcept -> simulation_recording {
    const auto whole = ended(step);
    return {
        .domain = step.domain,
        .seconds = step.time + step.interval,
        .temperature = whole.air.temperature,
        .density = whole.air.density,
        .step = step.interval / std::max(step.steps, 1U),
        .heat = whole.numbers.fuel.heat
    };
}

extern "C" auto simulation_fluid_field_place(const simulation_fluid_step* step, simulation_quantity quantity, field_picture* volume) noexcept -> simulation_fluid_role {
    const auto record = conditions_of(*step);
    const std::array<Quantity, simulation_quantity_count> rows{{
        {.role = simulation_fluid_role_velocity, .unit = parameter_unit_meter_per_second, .lanes = 3U, .staggered = 1U},
        {.role = simulation_fluid_role_pressure, .unit = parameter_unit_pascal, .scale = pressure_scale(record)},
        {.role = simulation_fluid_role_matter, .unit = parameter_unit_kelvin, .offset = record.temperature},
        {.role = simulation_fluid_role_matter, .first = 1U},
        {.role = simulation_fluid_role_matter, .unit = parameter_unit_kilogram_per_cubic_meter, .first = 2U},
        {.role = simulation_fluid_role_matter, .first = 3U},
        {.role = simulation_fluid_role_burning, .unit = parameter_unit_kilogram_per_cubic_meter_second, .first = 1U},
        {.role = simulation_fluid_role_burning, .unit = parameter_unit_watt_per_cubic_meter, .scale = record.heat, .first = 1U},
        {.role = simulation_fluid_role_color, .lanes = 3U, .weight = 4U},
        {.role = simulation_fluid_role_age, .unit = parameter_unit_second, .weight = 2U},
        {.role = simulation_fluid_role_faces, .first = 3U},
        {.role = simulation_fluid_role_vorticity, .unit = parameter_unit_per_second, .lanes = 4U},
        {.role = simulation_fluid_role_motion, .unit = parameter_unit_per_second, .first = 3U},
        {.role = simulation_fluid_role_motion, .unit = parameter_unit_meter_per_second, .lanes = 3U},
        {.role = simulation_fluid_role_origin, .unit = parameter_unit_meter, .lanes = 3U, .weight = 4U},
        {.role = simulation_fluid_role_alternate, .unit = parameter_unit_meter, .lanes = 3U, .weight = 4U},
        {.role = simulation_fluid_role_mixture},
        {.role = simulation_fluid_role_mixture, .unit = parameter_unit_meter, .first = 1U},
    }};
    const auto& stated = rows[quantity];
    *volume = field_of(record.domain, std::to_array(step->cells), stated, record.seconds);
    return static_cast<simulation_fluid_role>(stated.role);
}

// --- [PLAYBACK]

extern "C" auto simulation_play_at(const simulation_play* play, double shot) noexcept -> simulation_play_time {
    const auto keys = borrowed(play->keys.first, play->keys.count);
    const auto played = [&] {
        const double span = keys.back().shot - keys.front().shot;
        const double time = play->loop != 0U && span > 0.0 ? shot - span * std::floor((shot - keys.front().shot) / span) : shot;
        const auto next = std::ranges::upper_bound(keys, time, {}, &simulation_play_key::shot);
        const auto between = [&] {
            const auto& earlier = *std::prev(next);
            const double rate = (next->run - earlier.run) / (next->shot - earlier.shot);
            return simulation_play_time{.time = std::fma(time - earlier.shot, rate, earlier.run), .rate = rate};
        };
        return next == keys.begin() ? simulation_play_time{.time = keys.front().run} : next == keys.end() ? simulation_play_time{.time = keys.back().run} : between();
    };
    return keys.empty() ? simulation_play_time{.time = shot, .rate = 1.0} : played();
}

extern "C" auto simulation_fluid_blend_plan(const simulation_fluid_blend* blend, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return scheduling::stated(
        [&] {
            const auto cells = std::to_array(blend->cells);
            return every(bounded(blend->domain, cells),
                within("refinement", blend->refinement, 1U, simulation_most_refinement),
                within("share", blend->share, 0.0, 1.0),
                within("role", blend->role == simulation_fluid_role_picture ? +simulation_fluid_role_measures : +blend->role, +simulation_fluid_role_velocity, +simulation_fluid_role_mixture))
                .transform([&] {
                    Plan plan{*request, simulation_blend_role_result};
                    const auto content = [&](simulation_fluid_role role) { return stored(role, cells, refined(cells, blend->refinement)); };
                    const auto state = content(blend->role);
                    const auto velocity = content(simulation_fluid_role_velocity);
                    const auto faces = content(simulation_fluid_role_faces);
                    const auto picture =
                        blend->role == simulation_fluid_role_motion && cells[2] == 1U ? plan.result(simulation_blend_role_picture, content(simulation_fluid_role_picture)) : Resource::none;
                    run(plan,
                        "simulation_fluid_between",
                        std::to_array(state.extent),
                        {plan.result(simulation_blend_role_result, state), picture},
                        {.resources =
                                {plan.required(simulation_blend_role_before, state),
                                    plan.required(simulation_blend_role_after, state),
                                    plan.required(simulation_blend_role_forward, velocity),
                                    plan.required(simulation_blend_role_backward, velocity),
                                    plan.supplied(simulation_blend_role_earlier_faces, faces),
                                    plan.supplied(simulation_blend_role_later_faces, faces)},
                            .records = {Record{*blend}}});
                    return plan;
                });
        },
        storage,
        size,
        refusal);
}

// --- [PASS_ORDER]

extern "C" auto simulation_fluid_plan(const simulation_fluid_step* step, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*step, *request); }, storage, size, refusal);
}

extern "C" auto simulation_fluid_pictures_read(const simulation_fluid_step* step, field_picture_slot* slots, std::size_t count) noexcept -> std::size_t {
    return named([&] { return checked(*step).and_then([&] { return course_of(*step); }).transform([](const Course& course) static { return course.pictures; }); }, slots, count);
}

}
