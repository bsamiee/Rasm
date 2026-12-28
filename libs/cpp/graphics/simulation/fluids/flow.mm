#include "flow.hpp"

#include <cstddef>
#include <functional>
#include <limits>
#include <numbers>
#include <tuple>
#include <utility>

#include "data/outcomes/borrowed.hpp"
#include "graphics/scheduling/outcome.hpp"

namespace {

using data::outcomes::borrowed;
using data::outcomes::each;
using graphics::scheduling::Argument;
using graphics::scheduling::bytes;
using graphics::scheduling::Cause;
using graphics::scheduling::Failure;
using graphics::scheduling::failure;
using graphics::scheduling::Fill;
using graphics::scheduling::filled;
using graphics::scheduling::Pass;
using graphics::scheduling::Range;
using graphics::scheduling::reported;
using graphics::scheduling::required;
using graphics::scheduling::Transient;
using graphics::scheduling::Transients;
using graphics::scheduling::valid;
using graphics::simulation::along;
using graphics::simulation::Bodies;
using graphics::simulation::Bound_rows;
using graphics::simulation::cleared;
using graphics::simulation::count_of;
using graphics::simulation::dimensions;
using graphics::simulation::extent;
using graphics::simulation::flatten_passes;
using graphics::simulation::Fluid;
using graphics::simulation::follows_field;
using graphics::simulation::Kept_fields;
using graphics::simulation::Moment;
using graphics::simulation::Multigrid;
using graphics::simulation::volume;
using graphics::simulation::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto bundle = 4UZ;
constexpr auto line_radix = 16UZ;
constexpr auto even_share = 0.01F;
constexpr auto most_parts = 255.0F;
constexpr auto sources_list = offsetof(simulation_fluid_scene, sources) + 1U;
constexpr auto bodies_list = offsetof(simulation_fluid_scene, bodies) + 1U;

static_assert(offsetof(simulation_fluid_scene, fuel) == offsetof(Fluid::Whole, numbers.fuel) && offsetof(simulation_fluid_scene, air) == offsetof(Fluid::Whole, air));

struct Region {
    MTLSize first;
    MTLSize cells;
};

enum class Draft : std::uint8_t { matter, loads, vorticity, acceleration, predicted, provisional, drained };

// --- [OPERATIONS] ----------------------------------------------------------------------

auto drafted(MTLSize coarse, MTLSize fine) -> std::array<Transient, 7> {
    const auto alive = [](MTLPixelFormat format, MTLSize cells, std::size_t first, std::size_t last) static {
        return Transient{.content = volume(format, cells), .alive = {.first = first, .last = last}};
    };
    return {
        alive(MTLPixelFormatRGBA16Float, fine, 0U, 9U),
        alive(MTLPixelFormatRG16Float, coarse, 1U, 10U),
        alive(MTLPixelFormatRGBA16Float, coarse, 2U, 3U),
        alive(MTLPixelFormatRGBA16Float, coarse, 3U, 10U),
        alive(MTLPixelFormatRGBA16Float, coarse, 4U, 5U),
        alive(MTLPixelFormatRGBA16Float, coarse, 5U, 9U),
        alive(MTLPixelFormatR32Float, fine, 8U, 9U),
    };
}

auto drives(const simulation_fluid_scene& scene, float frame, std::span<const simulation_fluid_source> sources, std::span<const simulation_body> bodies, auto content) -> std::vector<Fluid::Drive> {
    const auto& fluid = scene.fluid;
    const auto& air = scene.air;
    const packed_float2 always{0.0F, std::numeric_limits<float>::infinity()};
    const auto length = [](packed_float3 way) static { return std::hypot(way.x, way.y, way.z); };
    const auto weighed = [&](packed_float2 active, float speed, float force, float excess, float smoke, float lighter = 0.0F) {
        const auto surplus = 1.0F / simulation_matter_volume(air, excess, lighter) - 1.0F + smoke / air.density;
        const auto pushed = (std::abs(fluid.buoyancy * surplus) * length(fluid.gravity) + force / air.density) / (1.0F + surplus);
        return Fluid::Drive{.active = active, .speed = speed + frame * pushed, .uneven = std::abs(surplus)};
    };
    const auto fed = [&](const simulation_fluid_source& source) {
        const auto& [matter, rates] = std::tie(source.matter, source.rates);
        const bool toward = source.supply == simulation_supply_toward;
        const auto given = [&](float value, float rate) { return toward ? (rate > 0.0F ? value : 0.0F) : value * rate * frame; };
        const auto spread = source.supply == simulation_supply_total ? 1.0F / content(source.shape) : 1.0F;
        const auto fuel = given(matter.fuel, rates.fuel) * (source.supply == simulation_supply_total ? spread / air.density : 1.0F);
        return weighed(source.active,
            source.push > 0.0F ? length(source.velocity) : 0.0F,
            length(source.force),
            given(matter.temperature - (toward ? air.temperature : 0.0F), rates.temperature),
            given(matter.smoke, rates.smoke) * spread,
            std::min(fuel, 1.0F) * simulation_fuel_lightness(scene.fuel));
    };
    const auto moved = [&](const simulation_body& body) {
        return weighed(always, length(body.velocity) + length(body.spin) * length(body.shape.extent), 0.0F, body.warming > 0.0F ? body.temperature - air.temperature : 0.0F, 0.0F);
    };
    auto made = std::vector{Fluid::Drive{.active = always, .speed = length(fluid.wind), .uneven = 0.0F}};
    made.append_range(sources | std::views::transform(fed));
    made.append_range(bodies | std::views::transform(moved));
    return made;
}

auto driven(const Fluid::Scene& scene, const Moment& moment, float Fluid::Drive::* measure) -> float {
    const auto met = [&](const Fluid::Drive& drive) {
        const bool active = static_cast<double>(drive.active.x) < moment.end() && moment.start() < static_cast<double>(drive.active.y);
        return active ? drive.*measure : 0.0F;
    };
    return std::ranges::fold_left(scene.drives | std::views::transform(met), 0.0F, [](float held, float next) static { return std::fmax(held, next); });
}

auto supplied(const simulation_domain& domain, MTLSize cells, const Bound_rows& rows) -> std::optional<Region> {
    struct Walk {
        std::size_t offset;
        std::array<std::size_t, 3> first;
        std::array<std::size_t, 3> last;
    };

    const auto taken = [&]<typename Value>(std::size_t offset, Value value) {
        std::ranges::copy(std::span{rows.bytes}.subspan(offset, sizeof(Value)), std::as_writable_bytes(std::span{&value, 1UZ}).begin());
        return value;
    };
    const std::array origin{domain.origin.x, domain.origin.y, domain.origin.z};
    const auto spacing = [&](std::size_t axis) { return dimensions(domain)[axis] / static_cast<float>(along(cells, axis)); };
    const auto narrowest =
        std::ranges::min(std::views::indices(3UZ) | std::views::transform([&](std::size_t axis) { return along(cells, axis) > 1U ? spacing(axis) : std::numeric_limits<float>::infinity(); }));
    const auto place = [&](std::size_t axis, float point) { return std::clamp((point - origin[axis]) / spacing(axis), 0.0F, static_cast<float>(along(cells, axis))); };
    const auto deep = [&](std::size_t axis) { return along(cells, axis) > 1U; };
    const auto met = [&](Walk held, const simulation_shape& shape) {
        const auto [x, y, z] = shape.extent;
        const std::array sides{x, y, z};
        const std::array center{shape.center.x, shape.center.y, shape.center.z};
        const bool turned = std::hypot(shape.turn.x, shape.turn.y, shape.turn.z) > 0.0F;
        std::ranges::for_each(std::views::indices(3UZ) | std::views::filter(deep), [&](std::size_t axis) {
            const auto wide = std::fmax(turned ? std::hypot(x, y, z) : sides[axis], narrowest) + narrowest;
            held.first[axis] = std::min(held.first[axis], static_cast<std::size_t>(std::floor(place(axis, center[axis] - wide))));
            held.last[axis] = std::max(held.last[axis], static_cast<std::size_t>(std::ceil(place(axis, center[axis] + wide))));
        });
        return held;
    };
    const Walk start{
        .offset = taken(0UZ, simulation_row{}).stride,
        .first = {deep(0U) ? cells.width : 0U, deep(1U) ? cells.height : 0U, deep(2U) ? cells.depth : 0U},
        .last = {deep(0U) ? 0U : 1U, deep(1U) ? 0U : 1U, deep(2U) ? 0U : 1U}
    };
    const auto walked = std::ranges::fold_left(std::views::indices(rows.count - 1U), start, [&](const Walk& held, std::uint32_t) {
        const auto feed = taken(held.offset + sizeof(simulation_row), simulation_fluid_feed{});
        auto next = feed.slot != 0U ? met(held, feed.source.shape) : held;
        next.offset += taken(held.offset, simulation_row{}).stride;
        return next;
    });
    const auto& [_, first, last] = walked;
    const auto length = [&](std::size_t axis) { return last[axis] - std::min(first[axis], last[axis]); };
    const Region region{.first = {.width = first[0], .height = first[1], .depth = first[2]}, .cells = {.width = length(0U), .height = length(1U), .depth = length(2U)}};
    return count_of(region.cells) > 0U ? std::optional{region} : std::nullopt;
}

auto found(const Fluid::State& state, simulation_measure measure) -> float { return borrowed(static_cast<const float*>(state.measures.contents), simulation_measures)[measure]; }

}

namespace graphics::simulation {

// --- [SCENE]

auto Fluid::scene(const simulation_fluid_scene& stated, double frame) const -> std::expected<Scene, Failure> {
    const auto fed = borrowed(stated.sources.first, stated.sources.count);
    const auto standing = borrowed(stated.bodies.first, stated.bodies.count);
    const auto& air = stated.air;
    const auto& fuel = stated.fuel;
    const auto reaches = [&](std::size_t list, std::size_t first, std::size_t length) {
        return std::ranges::any_of(borrowed(stated.follows.controls, stated.follows.control_count),
            [&](const field_control& control) { return control.rows == list && control.offset < first + length && first < control.offset + control.lanes * sizeof(float); });
    };
    const bool burns = fuel.rate > 0.0F || reaches(0U, offsetof(simulation_fluid_scene, fuel.rate), sizeof(float));
    const auto closed = [](const simulation_body& body) static { return !(body.openness > 0.0F); };
    const auto colorful = [](const simulation_fluid_source& source) static {
        const auto& color = source.matter.color;
        return (source.rates.smoke > 0.0F && (color.x != 1.0F || color.y != 1.0F || color.z != 1.0F)) || source.rates.color > 0.0F;
    };
    const auto build = [&](const std::shared_ptr<const Kept_fields>& follows, Bodies bodies) {
        const auto in_sources = [&](std::size_t first, std::size_t length) { return reaches(sources_list, first, length); };
        const auto content = [&](const simulation_shape& shape) {
            constexpr auto rounded = std::numbers::pi_v<float> / 6.0F;
            const std::array sides{2.0F * shape.extent.x, 2.0F * shape.extent.y, 2.0F * shape.extent.z};
            const auto side = [&](std::size_t axis) { return along(cells(), axis) > 1U ? std::fmax(sides[axis], spacing()[axis]) : spacing()[axis]; };
            return rounded * side(0U) * side(1U) * side(2U);
        };
        auto needed = named(*follows);
        const bool warm = std::ranges::any_of(standing, [](const simulation_body& body) static { return body.warming > 0.0F; });
        return Scene{
            .stated = {.numbers = {.fluid = stated.fluid, .fuel = fuel}, .air = air},
            .sources = fed | std::ranges::to<std::vector>(),
            .bodies = std::move(bodies),
            .follows = follows,
            .tracked = stated.tracked,
            .fenced = std::ranges::any_of(standing, closed) || reaches(bodies_list, offsetof(simulation_body, openness), sizeof(float)),
            .skins = warm || reaches(bodies_list, offsetof(simulation_body, warming), sizeof(float)) ? Skins::warming : Skins::resisting,
            .colored = (stated.tracked >> static_cast<unsigned>(simulation_quantity_color) & 1U) != 0U || std::ranges::any_of(fed, colorful)
                       || in_sources(offsetof(simulation_fluid_source, matter.color), sizeof(packed_float3)) || in_sources(offsetof(simulation_fluid_source, rates.color), sizeof(float)),
            .curled = stated.fluid.confinement > 0.0F || reaches(0U, offsetof(simulation_fluid_scene, fluid.confinement), sizeof(float)),
            .drives = drives(stated, static_cast<float>(frame), fed, standing, content),
            .needs = {.named = std::move(needed), .passing = stated.passing != 0U}
        };
    };
    return valid({
                     {.holds = air.density > 0.0F && (air.temperature > 0.0F || air.expansion > 0.0F), .reason = "what fills the box has a density, and a temperature or an expansion"},
                     {.holds = fed.size() <= simulation_most_sources, .reason = std::format("a scene takes at most {} sources", +simulation_most_sources)},
                     {.holds = std::ranges::all_of(fed, [](const simulation_fluid_source& source) static { return source.supply <= simulation_supply_total; }),
                         .reason = "a source gives matter in a way simulation_supply lists"},
                     {.holds = !burns || (fuel.heat_capacity > 0.0F && fuel.ignition > 0.0F && air.temperature > 0.0F && air.oxygen > 0.0F),
                         .reason = "fuel burns with a heat capacity and an ignition temperature, in air with temperature and oxygen"},
                 })
        .and_then([&] {
            const auto fits = [&](const field_control& control) {
                const auto end = control.offset + control.lanes * sizeof(float);
                const auto inside = [&](std::size_t list, std::size_t count, std::size_t length) { return control.rows == list && control.row < count && end <= length; };
                return inside(0U, 1U, offsetof(simulation_fluid_scene, tracked)) || inside(sources_list, fed.size(), sizeof(simulation_fluid_source))
                       || inside(bodies_list, standing.size(), sizeof(simulation_body));
            };
            return valid(
                {{.holds = std::ranges::all_of(borrowed(stated.follows.controls, stated.follows.control_count), fits),
                    .reason = "lie in the fluid, its fuel, its air, a source or a body",
                    .control = "follows.controls"}});
        })
        .and_then([&] { return Kept_fields::of(stated.follows); })
        .and_then(
            [&](const std::shared_ptr<const Kept_fields>& follows) { return Bodies::of(standing, follows, bodies_list).transform([&](Bodies bodies) { return build(follows, std::move(bodies)); }); })
        .and_then([&](Scene made) {
            return valid({{.holds = resolution_.solver != simulation_solver_transform || direct(made.fenced),
                             .reason = std::format("the transform solves a flow without walls on lines of at most {} cells, half where one end alone is open", +pressure_longest_line)}})
                .and_then([&] {
                    const auto begun =
                        std::ranges::fold_left(fed, frame, [&](double held, const simulation_fluid_source& source) { return std::fmax(held, static_cast<double>(source.active.x) + frame); });
                    return lowered(made, {.time = 0.0, .interval = begun});
                })
                .transform([&](const Lowered&) { return std::move(made); });
        });
}

auto Fluid::lowered(const Scene& scene, Field_moment moment) const -> std::expected<Lowered, Failure> {
    const auto whole = [](const field_control& control) static {
        constexpr std::array members{
            std::array{offsetof(simulation_fluid_scene, fluid.wind), sizeof(packed_float3)},
            std::array{offsetof(simulation_fluid_scene, fluid.diffusivity), sizeof(float)},
            std::array{offsetof(simulation_fluid_scene, fluid.sharpness), sizeof(float)},
            std::array{offsetof(simulation_fluid_scene, fuel.weight), sizeof(float)},
            std::array{offsetof(simulation_fluid_scene, air), sizeof(simulation_air)}
        };
        return std::ranges::any_of(members, [&](const auto& member) { return control.offset >= member[0] && control.offset < member[0] + member[1]; });
    };
    const auto fuels = [](const field_control& control) static { return control.offset >= offsetof(simulation_fluid_scene, fuel) && control.offset < offsetof(simulation_fluid_scene, air); };
    const auto fades = [](const field_control& control) static {
        return control.offset >= offsetof(simulation_fluid_scene, fluid.fading) && control.offset < offsetof(simulation_fluid_scene, fluid.viscosity);
    };
    const auto lifts = [](const field_control& control) static { return control.offset < offsetof(simulation_fluid_scene, fluid.wind); };
    const auto chosen = [](std::vector<field_control> controls, auto taken) static {
        std::erase_if(controls, std::not_fn(taken));
        return controls;
    };
    const auto followed_in = [](std::span<const field_control> controls, std::size_t first, std::size_t last) static {
        return std::ranges::any_of(controls, [&](const field_control& control) { return control.offset >= first && control.offset < last; });
    };
    const auto gives = [&](const simulation_fluid_source& source, std::span<const field_control> controls) {
        constexpr auto first = offsetof(simulation_fluid_source, rates);
        const auto rates = std::bit_cast<std::array<float, sizeof(simulation_matter_rates) / sizeof(float)>>(source.rates);
        return std::ranges::any_of(rates, [](float rate) static { return rate > 0.0F; }) || followed_in(controls, first, first + sizeof(simulation_matter_rates));
    };
    const auto pushes = [&](const simulation_fluid_source& source, std::span<const field_control> controls) {
        const bool given = source.push > 0.0F || source.expansion > 0.0F || std::hypot(source.force.x, source.force.y, source.force.z) > 0.0F;
        return given || followed_in(controls, offsetof(simulation_fluid_source, push), offsetof(simulation_fluid_source, active));
    };
    const auto& follows = *scene.follows;
    const auto own = follows.controls(0U);
    const bool mixes = scene.stated.numbers.fuel.mixing > 0.0F || std::ranges::any_of(own, fuels);
    const auto even = chosen(own, whole);
    const auto changing = chosen(own, [&](const field_control& control) { return !whole(control) && (fuels(control) || fades(control) || (mixes && lifts(control))); });
    const auto moving = chosen(own, [&](const field_control& control) { return !whole(control) && !fuels(control) && !fades(control); });
    const auto listed = [&](const simulation_fluid_numbers& numbers, std::span<const field_control> controls, auto takes) {
        const auto feed = [&](std::expected<Rows, Failure> held, const auto& entry) -> std::expected<Rows, Failure> {
            const auto& [index, source] = entry;
            const auto answered = follows.controls(sources_list, static_cast<std::size_t>(index));
            const auto active = std::min(static_cast<double>(source.active.y) - moment.time, moment.interval) - std::max(static_cast<double>(source.active.x) - moment.time, 0.0);
            const auto added = [&](Rows made) {
                const simulation_fluid_feed given{.source = source, .active = static_cast<float>(active), .slot = source.supply == simulation_supply_total ? made.count : 0U};
                return followed(std::move(made), follows, answered, source.shape.field, given, moment);
            };
            return active > 0.0 && takes(source, answered) ? std::move(held).and_then(added) : std::move(held);
        };
        return followed(Rows{}, follows, controls, 0U, numbers, moment).and_then([&](Rows rows) {
            return std::ranges::fold_left(std::views::enumerate(scene.sources), std::expected<Rows, Failure>{std::move(rows)}, feed);
        });
    };
    const auto numbers_in = [](const Rows& rows) static {
        simulation_fluid_numbers numbers{};
        std::ranges::copy(std::span{rows.bytes}.subspan(sizeof(simulation_row), sizeof(numbers)), std::as_writable_bytes(std::span{&numbers, 1UZ}).begin());
        return numbers;
    };
    auto stated = scene.stated;
    return settled(follows.graph(even, moment.time, moment.interval), std::as_writable_bytes(std::span{&stated, 1UZ}))
        .and_then([&] { return listed(stated.numbers, changing, gives); })
        .and_then([&](Rows matter) {
            return listed(numbers_in(matter), moving, pushes).transform([&](Rows forces) {
                const Whole settled_numbers{.numbers = numbers_in(forces), .air = stated.air};
                return Lowered{.whole = settled_numbers, .matter = bound(std::move(matter)), .forces = bound(std::move(forces))};
            });
        });
}

// --- [PRESSURE]

auto Fluid::sealed() const -> bool {
    return std::ranges::none_of(std::views::indices(3UZ),
        [&](std::size_t axis) { return along(cells(), axis) > 1U && (std::span{domain_.lower}[axis] == simulation_side_open || std::span{domain_.upper}[axis] == simulation_side_open); });
}

auto Fluid::spacing() const -> std::array<float, 3> {
    const auto [x, y, z] = dimensions(domain_);
    return {x / static_cast<float>(cells().width), y / static_cast<float>(cells().height), z / static_cast<float>(cells().depth)};
}

auto Fluid::lines() const -> std::vector<Line> {
    const std::span lower{domain_.lower};
    const std::span upper{domain_.upper};
    return std::views::indices(3UZ) | std::views::filter([&](std::size_t axis) { return along(cells(), axis) > 1U; }) | std::views::transform([&](std::size_t axis) {
        return Line{.axis = axis, .length = along(cells(), axis) * (lower[axis] == upper[axis] ? 1U : 2U)};
    }) | std::ranges::to<std::vector>();
}

auto Fluid::direct(bool fenced) const -> bool {
    const auto solved = lines();
    return !fenced && !solved.empty() && std::ranges::max(solved | std::views::transform(&Line::length)) <= pressure_longest_line;
}

auto Fluid::transformed(const Level& finest) const -> std::vector<Pass> {
    const auto& [cells, held, wanted, faces, drains] = finest;
    const auto forward = lines();
    const auto legs = 2U * forward.size() - 1U;
    const auto place = [&](std::size_t leg) { return (legs - leg) % 2U == 0U ? held : wanted; };
    return std::views::indices(legs) | std::views::transform([&](std::size_t leg) {
        const auto [axis, length] = forward[std::min(leg, legs - 1U - leg)];
        const auto rows = (along(cells, axis == 0U ? 1U : 0U) + bundle - 1U) / bundle * along(cells, axis == 2U ? 1U : 2U);
        const auto lanes = std::max(length / line_radix, 1UZ);
        const auto grouped = std::clamp(pressure_longest_line / std::max(length, line_radix), 1UZ, rows);
        return Pass{
            .kernel =
                {.name = "pressure_transform",
                    .constants =
                        {{.index = pressure_constant_axis, .value = static_cast<std::uint32_t>(axis)},
                            {.index = pressure_constant_cells, .value = static_cast<std::uint32_t>(along(cells, axis))},
                            {.index = pressure_constant_forward, .value = leg < forward.size()},
                            {.index = pressure_constant_inverse, .value = leg + 1U >= forward.size()}}},
            .grid = {.width = lanes, .height = rows, .depth = 1U},
            .textures = {place(leg + 1U), place(leg)},
            .arguments = {{.slot = 0U, .value = bytes(domain_)}},
            .group = MTLSize{.width = lanes, .height = grouped, .depth = 1U},
            .memory = {{.slot = 0U, .bytes = 2U * length * grouped * sizeof(simd_float4)}},
            .cut = scheduling_axis_flags_y
        };
    }) | std::ranges::to<std::vector>();
}

// --- [STEPS]

auto Fluid::stated(const Lowered& lowered, Span span, float rebased, std::uint32_t part) const -> simulation_fluid_step {
    return {
        .domain = domain_,
        .numbers = lowered.whole.numbers,
        .air = lowered.whole.air,
        .time = static_cast<float>(span.start),
        .interval = static_cast<float>(span.interval),
        .rebased = rebased,
        .sources = 0U,
        .even = span.even ? 1U : 0U,
        .sealed = sealed() ? 1U : 0U,
        .parts = span.parts,
        .part = part,
        .turn = span.turn
    };
}

auto Fluid::divided(const Scene& scene, const Lowered& lowered, const Drafts& drafts, const State& from, const State& into, Span span) const -> std::vector<scheduling::Step> {
    const auto& [levels, balance, parts, color, age] = drafts;
    const auto& [faces, walls, skins] = into.standing.enclosure;
    const auto& finest = levels.front();
    const auto fine = extent(into.matter);
    const auto drafted = [&](Draft draft) { return drafts_.texture(std::to_underlying(draft)); };
    const auto matter = drafted(Draft::matter);
    const auto loads = drafted(Draft::loads);
    const auto acceleration = drafted(Draft::acceleration);
    const auto predicted = drafted(Draft::predicted);
    const auto provisional = drafted(Draft::provisional);
    const auto drained = drafted(Draft::drained);
    const auto curl = scene.curled ? drafted(Draft::vorticity) : nil;
    const auto rebased = span.first ? from.air.temperature - lowered.whole.air.temperature : 0.0F;
    const auto earlier = from.standing.enclosure.faces;
    const auto moved = span.first && earlier != faces ? earlier : nil;
    const auto pass = [&](const char* kernel, MTLSize grid, std::vector<id<MTLTexture> _Nullable> textures, double weight = 1.0, std::uint32_t part = 0U) {
        return Pass{.kernel = {.name = kernel}, .grid = grid, .textures = std::move(textures), .arguments = {{.slot = 0U, .value = bytes(stated(lowered, span, rebased, part))}}, .weight = weight};
    };
    const auto summing = [](Pass summed, id<MTLBuffer> sums, std::size_t slot) static {
        summed.arguments.push_back({.slot = slot, .value = Range{.buffer = sums}});
        return summed;
    };
    const auto carried = [&](std::uint32_t part) {
        const std::array<id<MTLTexture> _Nullable, 3> draft{matter, color, age};
        const std::array<id<MTLTexture> _Nullable, 3> state{into.matter, into.color, into.age};
        const auto& [held, held_color, held_age] = part % 2U == 0U ? draft : state;
        const auto& [next, next_color, next_age] = part % 2U == 0U ? state : draft;
        return pass("simulation_matter_carry",
            fine,
            {next, next_color, next_age, held, held_color, held_age, into.velocity, faces, drained, provisional, into.pressure, loads, into.burning},
            color != nil || age != nil ? 12.0 : 6.0,
            part);
    };
    const auto fed = [&](Pass fields, const Bound_rows& rows) {
        auto record = stated(lowered, span, rebased);
        record.sources = rows.count - 1U;
        fields.kernel.constants = {follows_field(rows.follows)};
        fields.arguments = {{.slot = 0U, .value = bytes(record)}, {.slot = 1U, .value = rows.bytes}};
        fields.reached = rows.reached;
        return fields;
    };
    const auto iterated = [&] {
        const Multigrid grid{.domain = domain_, .levels = levels};
        auto passes = std::vector{pass("simulation_weights", finest.cells, {finest.faces, loads, faces})};
        passes.append_range(grid.coarsened());
        passes.append_range(flatten_passes(std::views::indices(resolution_.cycles) | std::views::transform([&](std::uint32_t) { return grid.cycled(0U, true); })));
        return passes;
    };
    const auto averaged = static_cast<double>(count_of(fine) / count_of(finest.cells));
    std::vector<scheduling::Step> passes{
        Fill{.range = Range{.buffer = balance}},
        Fill{.range = Range{.buffer = parts}},
    };
    const auto sources = static_cast<double>(lowered.matter.count);
    passes.append_range(supplied(domain_, fine, lowered.matter).transform([&](const Region& region) {
        auto measured = summing(fed(pass("simulation_matter_part", region.cells, {from.matter, faces}, sources), lowered.matter), parts, 2U);
        measured.origin = region.first;
        return measured;
    }));
    passes.push_back(summing(
        fed(pass("simulation_matter_change", fine, {matter, color, age, into.burning, from.matter, from.color, from.age, faces, skins, moved, from.velocity}, sources), lowered.matter), parts, 2U));
    passes.push_back(pass("simulation_matter_weigh", finest.cells, {loads, matter, into.burning}, averaged));
    passes.append_range(filled(curl).transform([&](id<MTLTexture> target) { return pass("simulation_vorticity", finest.cells, {target, from.velocity}); }));
    passes.push_back(summing(fed(pass("simulation_forces", finest.cells, {acceleration, from.velocity, curl, loads, faces}, static_cast<double>(lowered.forces.count)), lowered.forces), balance, 2U));
    passes.push_back(pass("simulation_velocity_predict", finest.cells, {predicted, from.velocity, faces}));
    passes.push_back(fed(pass("simulation_velocity", finest.cells, {provisional, from.velocity, faces, predicted, acceleration, loads, walls}), lowered.forces));
    passes.push_back(summing(pass("simulation_divergence", finest.cells, {finest.source, provisional, faces, walls, acceleration}), balance, 1U));
    passes.append_range((span.even ? transformed(finest) : iterated()) | std::views::as_rvalue);
    passes.push_back(pass("simulation_project", finest.cells, {into.velocity, provisional, into.pressure, loads, faces, walls}));
    passes.push_back(pass("simulation_matter_drain", fine, {drained, into.velocity, faces, provisional, into.pressure, loads}, 6.0));
    passes.append_range(std::views::indices(span.parts) | std::views::transform(carried));
    return passes;
}

auto Fluid::traced(const Lowered& lowered, const State& state, Span span) const -> std::vector<Pass> {
    const auto pass = [&](const char* kernel, std::vector<id<MTLTexture> _Nullable> textures) {
        return Pass{.kernel = {.name = kernel}, .grid = cells(), .textures = std::move(textures), .arguments = {{.slot = 0U, .value = bytes(stated(lowered, span))}}};
    };
    std::vector<Pass> passes;
    passes.append_range(filled(state.vorticity).transform([&](id<MTLTexture> target) { return pass("simulation_vorticity", {target, state.velocity}); }));
    passes.append_range(filled(state.motion).transform([&](id<MTLTexture> target) { return pass("simulation_motion", {target, state.picture, state.velocity, state.standing.enclosure.faces}); }));
    return passes;
}

auto Fluid::measured(const Lowered& lowered, const State& state, Span span) const -> Pass {
    const auto drafted = [&](Draft draft) { return drafts_.texture(std::to_underlying(draft)); };
    return {
        .kernel = {.name = "simulation_measured"},
        .grid = cells(),
        .textures = {state.velocity, drafted(Draft::acceleration), drafted(Draft::loads), state.matter, state.pressure},
        .arguments = {{.slot = 0U, .value = bytes(stated(lowered, span))}, {.slot = 1U, .value = Range{.buffer = state.measures}}},
        .weight = static_cast<double>(count_of(extent(state.matter))) / static_cast<double>(count_of(cells()))
    };
}

// --- [STATES]

auto Fluid::furnished(Fresh& fresh, const Scene& scene) const -> State {
    const auto fine = extent(drafts_.texture(std::to_underlying(Draft::matter)));
    const auto image = [&](bool wanted, MTLPixelFormat format, MTLSize size) { return wanted ? fresh.image(volume(format, size)) : nil; };
    const bool moves = scene.tracks(simulation_quantity_motion) || scene.tracks(simulation_quantity_divergence);
    return {
        .velocity = image(true, MTLPixelFormatRGBA16Float, cells()),
        .pressure = image(true, MTLPixelFormatR32Float, cells()),
        .matter = image(true, MTLPixelFormatRGBA16Float, fine),
        .burning = image(true, MTLPixelFormatRG16Float, fine),
        .color = image(scene.colored, MTLPixelFormatRGBA16Float, fine),
        .age = image(scene.tracks(simulation_quantity_age), MTLPixelFormatRG16Float, fine),
        .vorticity = image(scene.tracks(simulation_quantity_vorticity), MTLPixelFormatRGBA16Float, cells()),
        .motion = image(moves, MTLPixelFormatRGBA16Float, cells()),
        .picture = moves && cells().depth == 1U ? fresh.image({.format = MTLPixelFormatRG16Float, .extent = cells()}) : nil,
        .measures = fresh.room<float>(simulation_measures, MTLResourceStorageModeShared),
        .air = scene.stated.air,
        .fuel = scene.stated.numbers.fuel
    };
}

auto Fluid::blank(Step& step, const Scene& scene) const -> std::expected<State, Failure> {
    Fresh fresh{step.pool};
    auto state = furnished(fresh, scene);
    return fresh.lease().and_then([&](const std::shared_ptr<const Lease>& lease) {
        state.leases = {lease};
        const auto passes = std::array{state.velocity, state.pressure, state.matter, state.burning, state.color, state.age} | std::views::transform(cleared) | std::ranges::to<std::vector>();
        return step.schedule.run(passes)
            .and_then([&] { return step.schedule.fill(Range{.buffer = state.measures}); })
            .and_then([&] { return stood(step, domain_, scene.bodies, cells(), scene.skins, {}, state.leases); })
            .and_then([&](const Standing& standing) {
                state.standing = standing;
                return lowered(scene, {.time = step.moment.start(), .interval = step.moment.interval});
            })
            .and_then([&](const Lowered& given) { return step.schedule.run(traced(given, state, {.start = step.moment.start(), .interval = step.moment.interval})); })
            .transform([&] { return std::move(state); });
    });
}

auto Fluid::stepped(Step& step, const Scene& scene, const State& before) const -> std::expected<State, Failure> {
    const auto frame = step.moment.interval;
    const bool uneven = std::fmax(found(before, simulation_measure_uneven), driven(scene, step.moment, &Drive::uneven)) > even_share;
    const bool even = resolution_.solver == simulation_solver_transform || (resolution_.solver == simulation_solver_automatic && !uneven && direct(scene.fenced));
    const auto narrowest =
        std::ranges::min(std::views::indices(3UZ) | std::views::transform([&](std::size_t axis) { return along(cells(), axis) > 1U ? spacing()[axis] : std::numeric_limits<float>::infinity(); }));
    const auto crossed = std::fmax(found(before, simulation_measure_crossed), driven(scene, step.moment, &Drive::speed) / narrowest) * static_cast<float>(frame);
    const auto steps = static_cast<std::uint32_t>(std::clamp(std::ceil(crossed / resolution_.courant), 1.0F, static_cast<float>(resolution_.steps)));
    const auto parts = static_cast<std::uint32_t>(std::clamp(std::ceil(crossed * static_cast<float>(resolution_.refinement) / static_cast<float>(steps)), 1.0F, most_parts)) | 1U;
    const auto span = [&](std::uint32_t at) {
        const auto interval = frame / static_cast<double>(steps);
        return Span{
            .start = step.moment.start() + at * interval, .interval = interval, .even = even, .parts = parts, .turn = static_cast<std::uint32_t>(step.moment.frame) * steps + at, .first = at == 0U
        };
    };
    Fresh fresh{step.pool};
    Fresh scratch{step.pool};
    auto next = furnished(fresh, scene);
    next.interval = static_cast<float>(span(0U).interval);
    const auto like = [&](id<MTLTexture> _Nullable held) { return held != nil ? scratch.image(volume(held.pixelFormat, extent(held))) : nil; };
    Drafts drafts{
        .levels = levels_, .balance = scratch.room<simulation_balance>(1U), .parts = scratch.room<simulation_fluid_part>(scene.sources.size()), .color = like(next.color), .age = like(next.age)
    };
    drafts.levels.front().pressure = next.pressure;
    std::ranges::for_each(drafts.levels, [&](Level& level) { level.faces = even ? nil : scratch.image(volume(MTLPixelFormatRGBA16Float, level.cells)); });
    const auto solved = [&](State& into) {
        const auto divide = [&](std::uint32_t at) {
            return lowered(scene, {.time = span(at).start, .interval = span(at).interval}).and_then([&](const Lowered& given) {
                into.air = given.whole.air;
                into.fuel = given.whole.numbers.fuel;
                return step.schedule.run(divided(scene, given, drafts, at == 0U ? before : into, into, span(at)));
            });
        };
        return (even ? std::expected<void, Failure>{} : step.schedule.copy(before.pressure, into.pressure))
            .and_then([&] { return each(std::views::indices(steps), divide); })
            .and_then([&] { return lowered(scene, {.time = step.moment.end(), .interval = frame}); })
            .and_then([&](const Lowered& given) {
                const Span ended{.start = step.moment.end(), .interval = frame, .even = even};
                std::vector<scheduling::Step> passes{Fill{.range = Range{.buffer = into.measures}}, measured(given, into, ended)};
                passes.append_range(traced(given, into, ended));
                return step.schedule.run(passes);
            });
    };
    return scratch.lease().and_then([&](const auto&) { return fresh.lease(); }).and_then([&](const std::shared_ptr<const Lease>& lease) {
        next.leases = {lease};
        return stood(step, domain_, scene.bodies, cells(), scene.skins, before.standing, next.leases)
            .and_then([&](const Standing& standing) {
                next.standing = standing;
                return solved(next);
            })
            .transform([&] { return std::move(next); });
    });
}

auto Fluid::checked(const State& state) const -> std::expected<void, Failure> {
    return std::isfinite(found(state, simulation_measure_crossed)) ? std::expected<void, Failure>{} : failure(Cause::diverged, "the flow grew without bound");
}

// --- [FIELDS]

auto Fluid::field(const State& state, simulation_quantity quantity, double time, std::uint32_t slot) const -> std::expected<field_picture, Failure> {
    struct Row {
        id<MTLTexture> _Nullable texture;
        parameter_unit unit{parameter_unit_one};
        float scale{1.0F};
        float offset{};
        std::uint32_t first{};
        std::uint32_t lanes{1U};
        std::uint32_t weight{};
        std::uint32_t staggered{};
    };

    const auto read = [&] {
        const auto burned = state.fuel.rate > 0.0F ? state.burning : nil;
        const std::array<Row, simulation_quantities> rows{{
            {.texture = state.velocity, .unit = parameter_unit_meter_per_second, .lanes = 3U, .staggered = 1U},
            {.texture = state.pressure, .unit = parameter_unit_pascal, .scale = state.interval > 0.0F ? state.air.density / state.interval : 0.0F},
            {.texture = state.matter, .unit = parameter_unit_kelvin, .offset = state.air.temperature},
            {.texture = state.matter, .first = 1U},
            {.texture = state.matter, .unit = parameter_unit_kilogram_per_cubic_meter, .first = 2U},
            {.texture = state.matter, .first = 3U},
            {.texture = burned, .unit = parameter_unit_kilogram_per_cubic_meter_second, .first = 1U},
            {.texture = burned, .unit = parameter_unit_watt_per_cubic_meter, .scale = state.fuel.heat, .first = 1U},
            {.texture = state.color, .lanes = 3U, .weight = 4U},
            {.texture = state.age, .unit = parameter_unit_second, .weight = 2U},
            {.texture = state.standing.enclosure.faces, .first = 3U},
            {.texture = state.vorticity, .unit = parameter_unit_per_second, .lanes = 4U},
            {.texture = state.motion, .unit = parameter_unit_per_second, .first = 3U},
            {.texture = state.motion, .unit = parameter_unit_meter_per_second, .lanes = 3U},
        }};
        const auto& [texture, unit, scale, offset, first, lanes, weight, staggered] = rows[quantity];
        const auto placed = [&](id<MTLTexture> held) {
            auto volume = field_of(held, domain_, slot, time);
            volume.unit = unit;
            volume.scale = scale;
            volume.offset = offset;
            volume.first = first;
            volume.lanes = lanes;
            volume.weight = weight;
            volume.staggered = staggered;
            return volume;
        };
        return required(texture, nil, "the scene of this fluid does not keep that quantity", Cause::missing).transform(placed);
    };
    return valid({{.holds = quantity < simulation_quantities, .reason = "a quantity is one simulation_quantity lists"}}).and_then(read);
}

auto Fluid::motion(const State& state) const -> std::expected<motion_field, Failure> {
    const auto [x, y, _] = spacing();
    return required(state.picture, nil, "a flow one cell deep that tracks simulation_quantity_motion has a picture of it", Cause::missing).transform([&](id<MTLTexture>) {
        return motion_field{.across = {1.0F / x, 0.0F}, .down = {0.0F, -1.0F / y}, .span = 1.0F, .moment = 0.0F, .confident = 0U, .fit = picture_fit_stretched};
    });
}

// --- [OPENING]

auto Fluid::open(const simulation_library& library, const simulation_domain& domain, const simulation_resolution& resolution) -> std::expected<Fluid, Failure> {
    const auto make = [&] {
        const auto coarse = resolved(domain, resolution.cell);
        const auto fine = each_axis(coarse, [&](std::size_t length) { return length > 1U ? length * resolution.refinement : length; });
        const auto built = [&](MTLSize) {
            auto storing = library.storing();
            const auto picture = [&](MTLSize extent) { return storing.image(volume(MTLPixelFormatR32Float, extent)); };
            auto levels = hierarchy(coarse) | std::views::transform([](MTLSize extent) static { return Level{.cells = extent}; }) | std::ranges::to<std::vector>();
            std::ranges::for_each(levels, [&](Level& level) { level.source = picture(level.cells); });
            std::ranges::for_each(levels | std::views::drop(1), [&](Level& level) { level.pressure = picture(level.cells); });
            return std::move(storing.outcome).and_then([&] { return Transients::open(library.queue->memory(), drafted(coarse, fine)); }).transform([&](Transients drafts) {
                return Fluid{domain, resolution, std::move(levels), std::move(drafts)};
            });
        };
        return allocatable(fine).and_then(built);
    };
    return valid({
                     bounded(domain),
                     {.holds = resolution.cell > 0.0F && resolution.courant > 0.0F, .reason = "the cell and Courant number are above zero"},
                     {.holds = within(resolution.refinement, simulation_most_refinement), .reason = std::format("a refinement is 1 to {}", +simulation_most_refinement)},
                     {.holds = within(resolution.steps, simulation_most_steps), .reason = std::format("a frame takes 1 to {} steps", +simulation_most_steps)},
                     {.holds = within(resolution.cycles, simulation_most_cycles), .reason = std::format("a step takes 1 to {} multigrid cycles", +simulation_most_cycles)},
                     {.holds = resolution.solver <= simulation_solver_transform, .reason = "a resolution names a solver simulation_solver lists"},
                 })
        .and_then(make);
}

// --- [INTERFACE]

extern "C" auto simulation_fluid_create(
    simulation_world* world, const simulation_domain* domain, const simulation_resolution* resolution, const simulation_fluid_scene* scene, simulation_fluid** fluid, void** error) noexcept
    -> scheduling_status {
    return reported(error, [&] { return Fluid::open(world->held->library(), *domain, *resolution).and_then([&](Fluid solver) { return created(*world, std::move(solver), *scene, fluid); }); });
}

extern "C" auto simulation_fluid_edit(simulation_fluid* fluid, const simulation_fluid_scene* scene, void** error) noexcept -> scheduling_status {
    return reported(error, [&] { return fluid->held.edit(*scene); });
}

extern "C" auto simulation_fluid_field_read(const simulation_fluid* fluid, const simulation_frame* frame, simulation_quantity quantity, field_picture* volume, void** error) noexcept
    -> scheduling_status {
    return reported(error, [&] { return fluid->held.read(*frame, quantity, *volume); });
}

extern "C" auto simulation_fluid_motion_read(const simulation_fluid* fluid, const simulation_frame* frame, motion_field* motion, METAL_OBJECT(MTLTexture) _Nullable* picture, void** error) noexcept
    -> scheduling_status {
    return reported(error, [&] {
        return fluid->held.state(*frame).and_then([&](const Fluid::State& state) {
            return fluid->held.track->solver().motion(state).transform([&](const motion_field& held) {
                *motion = held;
                *picture = state.picture;
            });
        });
    });
}

extern "C" auto simulation_fluid_destroy(simulation_fluid* _Nullable fluid) noexcept -> void { std::default_delete<simulation_fluid>{}(fluid); }

}
