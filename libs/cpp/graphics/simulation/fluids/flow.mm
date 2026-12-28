#include "flow.hpp"

#include <limits>
#include <tuple>
#include <utility>

namespace {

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
using graphics::scheduling::viewed;
using graphics::simulation::along;
using graphics::simulation::cleared;
using graphics::simulation::count_of;
using graphics::simulation::dimensions;
using graphics::simulation::extent;
using graphics::simulation::flatten_passes;
using graphics::simulation::Fluid;
using graphics::simulation::Moment;
using graphics::simulation::Multigrid;
using graphics::simulation::Shapes;
using graphics::simulation::shapes;
using graphics::simulation::valid;
using graphics::simulation::volume;
using graphics::simulation::walled;
using graphics::simulation::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto bundle = 4UZ;
constexpr auto line_radix = 16UZ;
constexpr auto even_share = 0.01F;
constexpr auto most_parts = 255.0F;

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

auto drives(const simulation_fluid_scene& scene, float frame, std::span<const simulation_fluid_source> sources, std::span<const simulation_body> bodies) -> std::vector<Fluid::Drive> {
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
        return weighed(source.active,
            source.push > 0.0F ? length(source.velocity) : 0.0F,
            length(source.force),
            given(matter.temperature - (toward ? air.temperature : 0.0F), rates.temperature),
            given(matter.smoke, rates.smoke),
            scene.fuel != nullptr ? std::min(given(matter.fuel, rates.fuel), 1.0F) * simulation_fuel_lightness(*scene.fuel) : 0.0F);
    };
    const auto moved = [&](const simulation_body& body) {
        return weighed(always, length(body.velocity) + length(body.spin) * length(body.shape.extent), 0.0F, body.warming > 0.0F ? body.temperature - air.temperature : 0.0F, 0.0F);
    };
    auto made = std::vector{Fluid::Drive{.active = always, .speed = length(fluid.wind) + frame * fluid.turbulence, .uneven = 0.0F}};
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

auto found(const Fluid::State& state, simulation_measure measure) -> float { return viewed(static_cast<const float*>(state.measures.contents), simulation_measures)[measure]; }

}

namespace graphics::simulation {

// --- [SCENE]

auto Fluid::scene(const simulation_fluid_scene& stated, float frame) const -> std::expected<Scene, Failure> {
    const auto& [flow, air, tracked, passing, sources, source_count, bodies, body_count, fuel, force] = stated;
    const id<MTLTexture> _Nullable pushing = force;
    const auto fed = viewed(sources, source_count);
    const auto standing_bodies = viewed(bodies, body_count);
    const auto patchy = [](const simulation_fluid_source& source) static { return !(source.variation > 0.0F) || (source.patch > 0.0F && source.patch_life > 0.0F); };
    const auto closed = [](const simulation_body& body) static { return !(body.openness > 0.0F); };
    const auto dyeing = [](const simulation_fluid_source& source) static {
        const auto& color = source.matter.color;
        const bool tinted = source.rates.smoke > 0.0F && (color.x != 1.0F || color.y != 1.0F || color.z != 1.0F || source.shape.kind == simulation_shape_kind_picture);
        return tinted || source.rates.color > 0.0F;
    };
    const auto wanted = [&](simulation_quantity quantity) { return (tracked >> static_cast<unsigned>(quantity) & 1U) != 0U; };
    return valid({
                     {.holds = air.density > 0.0F && (air.temperature > 0.0F || air.expansion > 0.0F), .reason = "what fills the box has a density, and a temperature or an expansion"},
                     {.holds = pushing == nil || pushing.textureType == MTLTextureType3D, .reason = "a force is a volume texture"},
                     {.holds = !(flow.turbulence > 0.0F) || (flow.eddy > 0.0F && flow.eddy_life > 0.0F), .reason = "turbulence states the size and life of its eddies"},
                     {.holds = std::ranges::all_of(fed, patchy), .reason = "a source that varies states the size and life of its patches"},
                     {.holds = std::ranges::all_of(fed, [](const simulation_fluid_source& source) static { return source.supply <= simulation_supply_added; }),
                         .reason = "a source gives matter in a way simulation_supply lists"},
                     {.holds = fuel == nullptr || (fuel->heat_capacity > 0.0F && fuel->ignition > 0.0F && air.temperature > 0.0F && air.oxygen > 0.0F),
                         .reason = "fuel burns with a heat capacity and an ignition temperature, in air with temperature and oxygen"},
                 })
        .and_then([&] { return shapes(fed); })
        .and_then([&](Shapes feeding) {
            return shapes(standing_bodies).and_then([&](Shapes blocking) {
                const bool fenced = std::ranges::any_of(standing_bodies, closed);
                return valid({{.holds = resolution_.solver != simulation_solver_transform || direct(fenced),
                                 .reason = std::format("the transform solves a flow without walls on lines of at most {} cells, half where one end alone is open", +pressure_longest_line)}})
                    .transform([&] {
                        auto named = feeding.fields;
                        named.append_range(blocking.fields);
                        named.append_range(filled(pushing));
                        return Scene{
                            .fluid = flow,
                            .air = air,
                            .fuel = fuel != nullptr ? *fuel : simulation_fuel{},
                            .force = pushing,
                            .sources = std::move(feeding),
                            .bodies = std::move(blocking),
                            .fenced = fenced,
                            .warming = std::ranges::any_of(standing_bodies, [](const simulation_body& body) static { return body.warming > 0.0F; }),
                            .colored = wanted(simulation_quantity_color) || std::ranges::any_of(fed, dyeing),
                            .aged = wanted(simulation_quantity_age),
                            .drives = drives(stated, frame, fed, standing_bodies),
                            .needs = {.named = std::move(named), .passing = passing != 0U}
                        };
                    });
            });
        });
}

// --- [PRESSURE]

auto Fluid::sealed() const -> bool {
    return std::ranges::none_of(std::views::indices(3UZ),
        [&](std::size_t axis) { return along(cells(), axis) > 1U && (std::span{domain_.lower}[axis] == simulation_side_open || std::span{domain_.upper}[axis] == simulation_side_open); });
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
            .scratch = 2U * length * grouped * sizeof(simd_float4),
            .partition = graphics::scheduling::Axes::y
        };
    }) | std::ranges::to<std::vector>();
}

// --- [STEPS]

auto Fluid::divided(const Scene& scene, const Drafts& drafts, const State& from, const State& into, Span span) const -> std::vector<scheduling::Step> {
    const auto& [levels, balance, color, age] = drafts;
    const auto& [faces, walls, skins] = into.enclosure;
    const auto& sources = scene.sources;
    const auto& finest = levels.front();
    const auto fine = extent(into.matter);
    const auto drafted = [&](Draft draft) { return drafts_.texture(std::to_underlying(draft)); };
    const auto matter = drafted(Draft::matter);
    const auto loads = drafted(Draft::loads);
    const auto acceleration = drafted(Draft::acceleration);
    const auto predicted = drafted(Draft::predicted);
    const auto provisional = drafted(Draft::provisional);
    const auto drained = drafted(Draft::drained);
    const auto curl = scene.fluid.confinement > 0.0F ? drafted(Draft::vorticity) : nil;
    const auto moved = span.first && from.enclosure.faces != faces ? from.enclosure.faces : nil;
    const auto placed = [&](std::uint32_t part) {
        return Argument{
            .slot = 0U,
            .value = bytes(simulation_fluid_step{
                .domain = domain_,
                .fluid = scene.fluid,
                .air = scene.air,
                .fuel = scene.fuel,
                .time = static_cast<float>(span.start),
                .interval = span.interval,
                .rebased = span.first ? from.air.temperature - scene.air.temperature : 0.0F,
                .sources = sources.count,
                .even = span.even ? 1U : 0U,
                .sealed = sealed() ? 1U : 0U,
                .parts = span.parts,
                .part = part,
                .turn = span.turn
            })
        };
    };
    const auto pass = [&](const char* kernel, MTLSize grid, std::vector<id<MTLTexture> _Nullable> textures, double weight = 1.0, std::uint32_t part = 0U) {
        return Pass{.kernel = {.name = kernel}, .grid = grid, .textures = std::move(textures), .arguments = {placed(part)}, .weight = weight};
    };
    const auto balanced = [&](Pass summed, std::size_t slot) {
        summed.arguments.push_back({.slot = slot, .value = Range{.buffer = balance}});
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
    const auto fed = [&](Pass fields) {
        fields.arguments.push_back({.slot = 1U, .value = sources.records});
        fields.reached = sources.fields;
        fields.weight = static_cast<double>(1U + sources.count);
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
        fed(pass("simulation_matter_change", fine, {matter, color, age, into.burning, from.matter, from.color, from.age, faces, skins, moved, from.velocity})),
        pass("simulation_matter_weigh", finest.cells, {loads, matter, into.burning}, averaged),
    };
    passes.append_range(filled(curl).transform([&](id<MTLTexture> target) { return pass("simulation_vorticity", finest.cells, {target, from.velocity}); }));
    passes.push_back(balanced(fed(pass("simulation_forces", finest.cells, {acceleration, from.velocity, curl, loads, scene.force, faces})), 2U));
    passes.push_back(pass("simulation_velocity_predict", finest.cells, {predicted, from.velocity, faces}));
    passes.push_back(pass("simulation_velocity", finest.cells, {provisional, from.velocity, faces, predicted, acceleration, loads, walls}));
    passes.push_back(balanced(pass("simulation_divergence", finest.cells, {finest.source, provisional, faces, walls, acceleration}), 1U));
    passes.append_range((span.even ? transformed(finest) : iterated()) | std::views::as_rvalue);
    passes.push_back(pass("simulation_project", finest.cells, {into.velocity, provisional, into.pressure, loads, faces, walls}));
    passes.push_back(pass("simulation_matter_drain", fine, {drained, into.velocity, faces, provisional, into.pressure, loads}, 6.0));
    passes.append_range(std::views::indices(span.parts) | std::views::transform(carried));
    return passes;
}

auto Fluid::measured(const Scene& scene, const State& state, Span span) const -> Pass {
    const auto drafted = [&](Draft draft) { return drafts_.texture(std::to_underlying(draft)); };
    const simulation_fluid_step coming{.domain = domain_, .fluid = scene.fluid, .air = scene.air, .interval = span.interval, .even = span.even ? 1U : 0U};
    return {
        .kernel = {.name = "simulation_measured"},
        .grid = cells(),
        .textures = {state.velocity, drafted(Draft::acceleration), drafted(Draft::loads), state.matter, state.pressure},
        .arguments = {{.slot = 0U, .value = bytes(coming)}, {.slot = 1U, .value = Range{.buffer = state.measures}}},
        .weight = static_cast<double>(count_of(extent(state.matter))) / static_cast<double>(count_of(cells()))
    };
}

// --- [STATES]

auto Fluid::furnished(Fresh& fresh, const Scene& scene) const -> State {
    const auto fine = extent(drafts_.texture(std::to_underlying(Draft::matter)));
    const auto image = [&](bool wanted, MTLPixelFormat format, MTLSize size) { return wanted ? fresh.image(volume(format, size)) : nil; };
    return {
        .velocity = image(true, MTLPixelFormatRGBA16Float, cells()),
        .pressure = image(true, MTLPixelFormatR32Float, cells()),
        .matter = image(true, MTLPixelFormatRGBA16Float, fine),
        .burning = image(true, MTLPixelFormatRG16Float, fine),
        .color = image(scene.colored, MTLPixelFormatRGBA16Float, fine),
        .age = image(scene.aged, MTLPixelFormatRG16Float, fine),
        .measures = fresh.room<float>(simulation_measures, MTLResourceStorageModeShared),
        .air = scene.air,
        .fuel = scene.fuel
    };
}

auto Fluid::enclosed(Step& step, const Scene& scene, State state) const -> std::expected<State, Failure> {
    const auto made = [&] {
        Fresh fresh{step.pool};
        const auto shape = volume(MTLPixelFormatRGBA16Float, cells());
        state.enclosure = {.faces = fresh.image(shape), .walls = fresh.image(shape), .skins = scene.warming ? fresh.image(shape) : nil};
        return fresh.lease().and_then([&](const std::shared_ptr<const Lease>& lease) {
            state.enclosed = lease;
            state.leases.push_back(lease);
            return step.schedule.run(walled(domain_, scene.bodies, state.enclosure, scene.air.temperature));
        });
    };
    return (scene.bodies.count > 0U ? made() : std::expected<void, Failure>{}).transform([&] { return std::move(state); });
}

auto Fluid::blank(Step& step, const Scene& scene) const -> std::expected<State, Failure> {
    Fresh fresh{step.pool};
    auto state = furnished(fresh, scene);
    return fresh.lease().and_then([&](const std::shared_ptr<const Lease>& lease) {
        state.leases = {lease};
        const auto passes = std::array{state.velocity, state.pressure, state.matter, state.burning, state.color, state.age} | std::views::transform(cleared) | std::ranges::to<std::vector>();
        return step.schedule.run(passes).and_then([&] { return step.schedule.fill(Range{.buffer = state.measures}); }).and_then([&] { return enclosed(step, scene, std::move(state)); });
    });
}

auto Fluid::stepped(Step& step, const Scene& scene, const State& before) const -> std::expected<State, Failure> {
    const auto frame = static_cast<float>(step.moment.interval);
    const bool uneven = std::fmax(found(before, simulation_measure_uneven), driven(scene, step.moment, &Drive::uneven)) > even_share;
    const bool even = resolution_.solver == simulation_solver_transform || (resolution_.solver == simulation_solver_automatic && !uneven && direct(scene.fenced));
    const auto narrowest = std::ranges::min(std::views::indices(3UZ) | std::views::transform([&](std::size_t axis) {
        return along(cells(), axis) > 1U ? dimensions(domain_)[axis] / static_cast<float>(along(cells(), axis)) : std::numeric_limits<float>::infinity();
    }));
    const auto crossed = std::fmax(found(before, simulation_measure_crossed), driven(scene, step.moment, &Drive::speed) / narrowest) * frame;
    const auto steps = static_cast<std::uint32_t>(std::clamp(std::ceil(crossed / resolution_.courant), 1.0F, static_cast<float>(resolution_.steps)));
    const auto parts = static_cast<std::uint32_t>(std::clamp(std::ceil(crossed * static_cast<float>(resolution_.refinement) / static_cast<float>(steps)), 1.0F, most_parts)) | 1U;
    const auto span = [&](std::uint32_t at) {
        const auto interval = frame / static_cast<float>(steps);
        return Span{
            .start = step.moment.start() + at * static_cast<double>(interval),
            .interval = interval,
            .even = even,
            .parts = parts,
            .turn = static_cast<std::uint32_t>(step.moment.frame) * steps + at,
            .first = at == 0U
        };
    };
    Fresh fresh{step.pool};
    Fresh scratch{step.pool};
    auto next = furnished(fresh, scene);
    next.interval = span(0U).interval;
    const auto like = [&](id<MTLTexture> _Nullable held) { return held != nil ? scratch.image(volume(held.pixelFormat, extent(held))) : nil; };
    Drafts drafts{.levels = levels_, .balance = scratch.room<simulation_balance>(1U), .color = like(next.color), .age = like(next.age)};
    drafts.levels.front().pressure = next.pressure;
    std::ranges::for_each(drafts.levels, [&](Level& level) { level.faces = even ? nil : scratch.image(volume(MTLPixelFormatRGBA16Float, level.cells)); });
    const auto solved = [&](const State& into) {
        return (even ? std::expected<void, Failure>{} : step.schedule.copy(before.pressure, into.pressure))
            .and_then([&] { return each(std::views::indices(steps), [&](std::uint32_t at) { return step.schedule.run(divided(scene, drafts, at == 0U ? before : into, into, span(at))); }); })
            .and_then([&] { return step.schedule.fill(Range{.buffer = into.measures}); })
            .and_then([&] { return step.schedule.run(measured(scene, into, {.start = step.moment.end(), .interval = frame, .even = even})); });
    };
    return scratch.lease().and_then([&](const auto&) { return fresh.lease(); }).and_then([&](const std::shared_ptr<const Lease>& lease) {
        next.leases = {lease};
        next.enclosure = step.begins ? Enclosure{} : before.enclosure;
        next.enclosed = step.begins ? nullptr : before.enclosed;
        return (step.begins ? enclosed(step, scene, std::move(next)) : std::expected<State, Failure>{std::move(next)}).and_then([&](State into) {
            return solved(into).transform([&] { return std::move(into); });
        });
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
            {.texture = state.enclosure.faces, .first = 3U},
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
            return std::move(storing.outcome).and_then([&] { return Transients::open(library.queue().memory(), drafted(coarse, fine)); }).transform([&](Transients drafts) {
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

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto simulation_fluid_create(
    simulation_world* world, const simulation_domain* domain, const simulation_resolution* resolution, const simulation_fluid_scene* scene, simulation_fluid** fluid, void** error) noexcept
    -> scheduling_status {
    return reported(error, [&] {
        return Fluid::open(world->held->library(), *domain, *resolution).and_then([&](Fluid solver) {
            return solver.scene(*scene, static_cast<float>(world->held->clock()->frame)).transform([&](Fluid::Scene first) {
                *fluid = new simulation_fluid{.held = {world->held, std::move(solver), std::move(first)}};
            });
        });
    });
}

auto simulation_fluid_edit(simulation_fluid* fluid, const simulation_fluid_scene* scene, void** error) noexcept -> scheduling_status {
    return reported(error, [&] {
        const auto& [world, track] = fluid->held;
        return track->solver().scene(*scene, static_cast<float>(world->clock()->frame)).transform([&](Fluid::Scene next) { fluid->held.edit(std::move(next)); });
    });
}

auto simulation_fluid_field_read(const simulation_fluid* fluid, const simulation_frame* frame, simulation_quantity quantity, field_picture* volume, void** error) noexcept -> scheduling_status {
    return reported(error, [&] {
        return fluid->held.state(*frame)
            .and_then([&](const Fluid::State& state) { return fluid->held.track->solver().field(state, quantity, frame->held->time(), volume->picture.slot); })
            .transform([&](const field_picture& held) { *volume = held; });
    });
}

auto simulation_fluid_destroy(simulation_fluid* _Nullable fluid) noexcept -> void { std::default_delete<simulation_fluid>{}(fluid); }
