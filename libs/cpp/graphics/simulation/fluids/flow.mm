#include "flow.hpp"

#include <functional>
#include <limits>
#include <numbers>
#include <numeric>
#include <tuple>
#include <utility>

namespace {

using data::outcomes::each;
using graphics::scheduling::Argument;
using graphics::scheduling::bytes;
using graphics::scheduling::Cause;
using graphics::scheduling::contain;
using graphics::scheduling::Failure;
using graphics::scheduling::failure;
using graphics::scheduling::filled;
using graphics::scheduling::Pass;
using graphics::scheduling::Range;
using graphics::scheduling::reported;
using graphics::scheduling::Schedule;
using graphics::scheduling::Storing;
using graphics::scheduling::Transient;
using graphics::scheduling::Transients;
using graphics::scheduling::viewed;
using graphics::simulation::allocatable;
using graphics::simulation::along;
using graphics::simulation::bounded;
using graphics::simulation::cleared;
using graphics::simulation::count_of;
using graphics::simulation::dimensions;
using graphics::simulation::Drive;
using graphics::simulation::each_axis;
using graphics::simulation::Enclosure;
using graphics::simulation::extent;
using graphics::simulation::flatten_passes;
using graphics::simulation::Flow_state;
using graphics::simulation::furnished;
using graphics::simulation::hierarchy;
using graphics::simulation::Level;
using graphics::simulation::Line;
using graphics::simulation::Multigrid;
using graphics::simulation::resolved;
using graphics::simulation::Scene;
using graphics::simulation::Shapes;
using graphics::simulation::shapes;
using graphics::simulation::Timeline;
using graphics::simulation::valid;
using graphics::simulation::volume;
using graphics::simulation::walled;
using graphics::simulation::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto bundle = 4UZ;
constexpr auto line_radix = 16UZ;
constexpr auto even_share = 0.01F;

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

auto copied(Schedule& schedule, const Flow_state& from, const Flow_state& into) -> std::expected<void, Failure> {
    return each(std::views::zip(from.textures(), into.textures()), [&](const auto& pair) {
        const auto& [source, target] = pair;
        return target != nil ? schedule.copy(source, target) : std::expected<void, Failure>{};
    });
}

auto drives(const simulation_fluid_scene& scene, float frame, std::span<const simulation_fluid_source> sources, std::span<const simulation_body> bodies) -> std::vector<Drive> {
    const auto& [fluid, air, _, _, _, _, _, _, _] = scene;
    const packed_float2 always{0.0F, std::numeric_limits<float>::infinity()};
    const auto length = [](packed_float3 way) static { return std::hypot(way.x, way.y, way.z); };
    const auto weighed = [&](packed_float2 active, float speed, float force, float excess, float smoke) {
        const auto surplus = 1.0F / simulation_matter_volume(air, excess) - 1.0F + smoke / air.density;
        const auto pushed = (std::abs(fluid.buoyancy * surplus) * length(fluid.gravity) + force / air.density) / (1.0F + surplus);
        return Drive{.active = active, .speed = speed + frame * pushed, .uneven = std::abs(surplus)};
    };
    const auto fed = [&](const simulation_fluid_source& source) {
        const auto& [matter, rates] = std::tie(source.matter, source.rates);
        const bool toward = source.supply == simulation_supply_toward;
        const auto given = [&](float value, float rate) { return toward ? (rate > 0.0F ? value : 0.0F) : value * rate * frame; };
        return weighed(source.active,
            source.push > 0.0F ? length(source.velocity) : 0.0F,
            length(source.force),
            given(matter.temperature - (toward ? air.temperature : 0.0F), rates.temperature),
            given(matter.smoke, rates.smoke));
    };
    const auto moved = [&](const simulation_body& body) {
        return weighed(always, length(body.velocity) + length(body.spin) * length(body.shape.extent), 0.0F, body.warming > 0.0F ? body.temperature - air.temperature : 0.0F, 0.0F);
    };
    auto made = std::vector{Drive{.active = always, .speed = length(fluid.wind) + frame * fluid.turbulence, .uneven = 0.0F}};
    made.append_range(sources | std::views::transform(fed));
    made.append_range(bodies | std::views::transform(moved));
    return made;
}

}

// --- [SCENE]

auto simulation_fluid::edit(const simulation_fluid_scene& next) -> std::expected<void, Failure> {
    const auto& [flow, air, tracked, sources, source_count, bodies, body_count, fuel, force] = next;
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
                return valid({{.holds = resolution.solver != simulation_solver_transform || direct(fenced),
                                 .reason = std::format("the transform solves a flow without walls on lines of at most {} cells, half where one end alone is open", +pressure_longest_line)}})
                    .transform([&] {
                        timeline.change(Scene{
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
                            .drives = drives(next, resolution.frame, fed, standing_bodies)
                        });
                    });
            });
        });
}

auto simulation_fluid::stored(Flow_state& state, bool colored, bool aged) const -> std::expected<void, Failure> {
    const auto device = library.device();
    const auto coarse = levels.front().cells;
    const auto fine = extent(drafts.texture(std::to_underlying(Draft::matter)));
    const auto kept = [&](id<MTLTexture> _Nullable __strong& held, bool wanted, MTLPixelFormat format, MTLSize cells) {
        held = wanted ? held : nil;
        return furnished(device, held, wanted, volume(format, cells));
    };
    return kept(state.velocity, true, MTLPixelFormatRGBA16Float, coarse)
        .and_then([&] { return kept(state.pressure, true, MTLPixelFormatR32Float, coarse); })
        .and_then([&] { return kept(state.matter, true, MTLPixelFormatRGBA16Float, fine); })
        .and_then([&] { return kept(state.burning, true, MTLPixelFormatRG16Float, fine); })
        .and_then([&] { return kept(state.color, colored, MTLPixelFormatRGBA16Float, fine); })
        .and_then([&] { return kept(state.age, aged, MTLPixelFormatRG16Float, fine); });
}

auto simulation_fluid::entered(Schedule& schedule) -> std::expected<void, Failure> {
    const auto next = timeline.scene();
    const auto device = library.device();
    const auto cells = levels.front().cells;
    const auto enclosed = [&] {
        const auto shape = volume(MTLPixelFormatRGBA16Float, cells);
        return furnished(device, enclosure_next.faces, true, shape)
            .and_then([&] { return furnished(device, enclosure_next.walls, true, shape); })
            .and_then([&] {
                enclosure_next.skins = next->warming ? enclosure_next.skins : nil;
                return furnished(device, enclosure_next.skins, next->warming, shape);
            })
            .and_then([&] { return schedule.run(walled(domain, next->bodies, enclosure_next, next->air.temperature)); });
    };
    const auto enter = [&] {
        enclosure_next = next->bodies.count > 0U ? enclosure_next : Enclosure{};
        return next->bodies.count > 0U ? enclosed() : std::expected<void, Failure>{};
    };
    return scene != next ? enter().transform([&] {
        std::swap(enclosure, enclosure_next);
        scene = next;
    })
                         : std::expected<void, Failure>{};
}

// --- [PRESSURE]

auto simulation_fluid::lines() const -> std::vector<Line> {
    const std::span lower{domain.lower};
    const std::span upper{domain.upper};
    const auto& cells = levels.front().cells;
    return std::views::indices(3UZ) | std::views::filter([&](std::size_t axis) { return along(cells, axis) > 1U; }) | std::views::transform([&](std::size_t axis) {
        return Line{.axis = axis, .length = along(cells, axis) * (lower[axis] == upper[axis] ? 1U : 2U)};
    }) | std::ranges::to<std::vector>();
}

auto simulation_fluid::direct(bool fenced) const -> bool {
    const auto solved = lines();
    return !fenced && !solved.empty() && std::ranges::max(solved | std::views::transform(&Line::length)) <= pressure_longest_line;
}

auto simulation_fluid::transformed() const -> std::vector<Pass> {
    const auto& [cells, held, wanted, faces, drains] = levels.front();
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
            .arguments = {{.slot = 0U, .value = bytes(domain)}},
            .group = MTLSize{.width = lanes, .height = grouped, .depth = 1U},
            .scratch = 2U * length * grouped * sizeof(simd_float4),
            .partition = graphics::scheduling::Axes::y
        };
    }) | std::ranges::to<std::vector>();
}

// --- [STEPS]

auto simulation_fluid::stepped(Schedule& schedule, const Flow_state& from, const Flow_state& into, Span span) const -> std::expected<void, Failure> {
    const auto& [fluid, air, fuel, force, sources, _, _, _, _, _, _] = *scene;
    const auto& [faces, walls, skins] = enclosure;
    const auto& finest = levels.front();
    const auto fine = extent(into.matter);
    const auto drafted = [&](Draft draft) { return drafts.texture(std::to_underlying(draft)); };
    const auto matter = drafted(Draft::matter);
    const auto loads = drafted(Draft::loads);
    const auto acceleration = drafted(Draft::acceleration);
    const auto predicted = drafted(Draft::predicted);
    const auto provisional = drafted(Draft::provisional);
    const auto drained = drafted(Draft::drained);
    const auto curl = fluid.confinement > 0.0F ? drafted(Draft::vorticity) : nil;
    const auto color = into.color != nil ? color_draft : nil;
    const auto age = into.age != nil ? age_draft : nil;
    const Argument placed{
        .slot = 0U,
        .value = bytes(simulation_fluid_step{
            .domain = domain, .fluid = fluid, .air = air, .fuel = fuel, .time = static_cast<float>(span.start), .interval = span.interval, .sources = sources.count, .even = span.even ? 1U : 0U
        })
    };
    const auto pass = [&](const char* kernel, MTLSize grid, std::vector<id<MTLTexture> _Nullable> textures, double weight = 1.0) {
        return Pass{.kernel = {.name = kernel}, .grid = grid, .textures = std::move(textures), .arguments = {placed}, .weight = weight};
    };
    const auto fed = [&](Pass fields) {
        fields.arguments.push_back({.slot = 1U, .value = sources.records});
        fields.reached = sources.fields;
        fields.weight = static_cast<double>(1U + sources.count);
        return fields;
    };
    const auto iterated = [&] {
        const Multigrid grid{.domain = domain, .levels = levels};
        auto passes = std::vector{pass("simulation_weights", finest.cells, {finest.faces, loads, faces})};
        passes.append_range(grid.coarsened());
        passes.append_range(flatten_passes(std::views::indices(resolution.cycles) | std::views::transform([&](std::uint32_t) { return grid.cycled(0U, true); })));
        return passes;
    };
    const auto averaged = static_cast<double>(count_of(fine) / count_of(finest.cells));
    std::vector passes{
        fed(pass("simulation_matter_change", fine, {matter, color, age, into.burning, from.matter, from.color, from.age, faces, skins})),
        pass("simulation_matter_weigh", finest.cells, {loads, matter, into.burning}, averaged),
    };
    passes.append_range(filled(curl).transform([&](id<MTLTexture> target) { return pass("simulation_vorticity", finest.cells, {target, from.velocity}); }));
    passes.push_back(fed(pass("simulation_forces", finest.cells, {acceleration, from.velocity, curl, loads, force})));
    passes.push_back(pass("simulation_velocity_predict", finest.cells, {predicted, from.velocity, faces}));
    passes.push_back(pass("simulation_velocity", finest.cells, {provisional, from.velocity, faces, predicted, acceleration, loads, walls}));
    passes.push_back(pass("simulation_divergence", finest.cells, {finest.source, provisional, faces, walls, acceleration}));
    passes.append_range((span.even ? transformed() : iterated()) | std::views::as_rvalue);
    passes.push_back(pass("simulation_project", finest.cells, {into.velocity, provisional, into.pressure, loads, faces, walls}));
    passes.push_back(pass("simulation_matter_drain", fine, {drained, into.velocity, faces, provisional, into.pressure, loads, into.burning}, 6.0));
    passes.push_back(pass("simulation_matter_carry",
        fine,
        {into.matter, into.color, into.age, matter, color, age, into.velocity, faces, drained, provisional, into.pressure, loads, into.burning},
        color != nil || age != nil ? 12.0 : 6.0));
    return schedule.run(passes);
}

auto simulation_fluid::driven(double start, float Drive::* measure) const -> float {
    const auto met = [&](const Drive& drive) {
        const bool active = static_cast<double>(drive.active.x) < start + static_cast<double>(resolution.frame) && start < static_cast<double>(drive.active.y);
        return active ? drive.*measure : 0.0F;
    };
    return std::ranges::fold_left(scene->drives | std::views::transform(met), 0.0F, [](float held, float next) static { return std::fmax(held, next); });
}

auto simulation_fluid::framed(Schedule& schedule) -> std::expected<void, Failure> {
    const auto start = timeline.time();
    const auto device = library.device();
    const auto& cells = levels.front().cells;
    std::optional<Flow_state> spare;
    const auto furnish = [&](bool even) {
        const auto matter = drafts.texture(std::to_underlying(Draft::matter));
        return stored(fresh, scene->colored, scene->aged)
            .and_then([&] { return furnished(device, color_draft, scene->colored, volume(MTLPixelFormatRGBA16Float, extent(matter))); })
            .and_then([&] { return furnished(device, age_draft, scene->aged, volume(MTLPixelFormatRG16Float, extent(matter))); })
            .and_then([&] { return each(levels, [&](Level& level) { return furnished(device, level.faces, !even, volume(MTLPixelFormatRGBA16Float, level.cells)); }); });
    };
    const auto solve = [&](bool even) {
        const auto narrowest = std::ranges::min(std::views::indices(3UZ) | std::views::transform([&](std::size_t axis) {
            return along(cells, axis) > 1U ? dimensions(domain)[axis] / static_cast<float>(along(cells, axis)) : std::numeric_limits<float>::infinity();
        }));
        const auto crossed = std::fmax(standing.crossed, driven(start, &Drive::speed) / narrowest) * static_cast<float>(resolution.refinement) * resolution.frame;
        const auto steps = static_cast<std::uint32_t>(std::clamp(std::ceil(crossed / resolution.courant), 1.0F, static_cast<float>(resolution.steps)));
        fresh.interval = resolution.frame / static_cast<float>(steps);
        levels.front().pressure = fresh.pressure;
        return (even ? std::expected<void, Failure>{} : schedule.copy(standing.pressure, fresh.pressure)).and_then([&] {
            return each(std::views::indices(steps), [&](std::uint32_t step) {
                return stepped(schedule, step == 0U ? standing : fresh, fresh, {.start = start + step * static_cast<double>(fresh.interval), .interval = fresh.interval, .even = even});
            });
        });
    };
    const auto measure = [&](bool even) {
        const simulation_fluid_step coming{.domain = domain, .fluid = scene->fluid, .air = scene->air, .interval = resolution.frame, .even = even ? 1U : 0U};
        const auto drafted = [&](Draft draft) { return drafts.texture(std::to_underlying(draft)); };
        return schedule.fill(Range{.buffer = measures}).and_then([&] {
            return schedule.run(Pass{
                .kernel = {.name = "simulation_measured"},
                .grid = cells,
                .textures = {fresh.velocity, drafted(Draft::acceleration), drafted(Draft::loads), fresh.matter, fresh.pressure},
                .arguments = {{.slot = 0U, .value = bytes(coming)}, {.slot = 1U, .value = Range{.buffer = measures}}},
                .weight = static_cast<double>(count_of(extent(fresh.matter))) / static_cast<double>(count_of(cells))
            });
        });
    };
    return schedule
        .finish([&] {
            return entered(schedule).and_then([&] {
                const bool uneven = std::fmax(standing.uneven, driven(start, &Drive::uneven)) > even_share;
                const bool even = resolution.solver == simulation_solver_transform || (resolution.solver == simulation_solver_automatic && !uneven && direct(scene->fenced));
                return furnish(even).and_then([&] { return solve(even); }).and_then([&] { return measure(even); }).and_then([&] {
                    spare = spared();
                    return spare ? copied(schedule, fresh, *spare) : std::expected<void, Failure>{};
                });
            });
        })
        .and_then([&] {
            const std::span measured{static_cast<const float*>(measures.contents), simulation_measures};
            fresh.crossed = measured[simulation_measure_crossed];
            fresh.uneven = measured[simulation_measure_uneven];
            return std::isfinite(fresh.crossed) ? std::expected<void, Failure>{} : failure(Cause::diverged, "the flow grew without bound");
        })
        .transform([&] {
            std::swap(standing, fresh);
            timeline.pass(spare.transform([&](Flow_state kept) {
                std::tie(kept.crossed, kept.uneven, kept.interval) = std::tie(standing.crossed, standing.uneven, standing.interval);
                return kept;
            }));
        });
}

// --- [HISTORY]

auto simulation_fluid::spared() -> std::optional<Flow_state> {
    const auto size = std::ranges::fold_left(fresh.textures() | std::views::transform([](id<MTLTexture> _Nullable held) static { return held.allocatedSize; }), 1UZ, std::plus{});
    const auto made = [&] {
        Flow_state kept{};
        return stored(kept, fresh.color != nil, fresh.age != nil) ? std::optional{kept} : std::nullopt;
    };
    return timeline.keeps_next(resolution.history / size) ? made() : std::nullopt;
}

auto simulation_fluid::restored(Schedule& schedule, const std::optional<Flow_state>& kept) -> std::expected<void, Failure> {
    const auto emptied = [&] { return each(std::array{standing.velocity, standing.pressure, standing.matter, standing.burning}, [&](id<MTLTexture> held) { return schedule.run(cleared(held)); }); };
    return stored(standing, kept && kept->color != nil, kept && kept->age != nil)
        .and_then([&] { return schedule.finish([&] { return kept ? copied(schedule, *kept, standing) : emptied(); }); })
        .transform([&] {
            const auto numbers = kept.value_or(Flow_state{});
            std::tie(standing.crossed, standing.uneven, standing.interval) = std::tie(numbers.crossed, numbers.uneven, numbers.interval);
            scene.reset();
        });
}

auto simulation_fluid::advance(double time, scheduling_pace pace) -> std::expected<void, Failure> {
    return timeline.frame_at(time).and_then([&](std::uint64_t target) {
        const auto reached = [&] {
            auto schedule = library.schedule(pace);
            return schedule.finish([&] {
                return timeline.reach(
                                   target, scene != nullptr, [&](const std::optional<Flow_state>& kept) { return restored(schedule, kept); }, [&] { return framed(schedule); })
                    .and_then([&] { return entered(schedule); });
            });
        };
        return contain(reached).transform_error([&](Failure cause) {
            scene.reset();
            return cause;
        });
    });
}

// --- [FIELDS]

auto simulation_fluid::field(simulation_quantity quantity, std::uint32_t slot) const -> std::expected<field_volume, Failure> {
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
        const auto burned = scene->fuel.rate > 0.0F ? standing.burning : nil;
        const std::array<Row, simulation_quantities> rows{{
            {.texture = standing.velocity, .unit = parameter_unit_meter_per_second, .lanes = 3U, .staggered = 1U},
            {.texture = standing.pressure, .unit = parameter_unit_pascal, .scale = standing.interval > 0.0F ? scene->air.density / standing.interval : 0.0F},
            {.texture = standing.matter, .unit = parameter_unit_kelvin, .offset = scene->air.temperature},
            {.texture = standing.matter, .first = 1U},
            {.texture = standing.matter, .unit = parameter_unit_kilogram_per_cubic_meter, .first = 2U},
            {.texture = standing.matter, .first = 3U},
            {.texture = burned, .unit = parameter_unit_kilogram_per_cubic_meter_second, .first = 1U},
            {.texture = burned, .unit = parameter_unit_watt_per_cubic_meter, .scale = scene->fuel.heat, .first = 1U},
            {.texture = standing.color, .lanes = 3U, .weight = 4U},
            {.texture = standing.age, .unit = parameter_unit_second, .weight = 2U},
            {.texture = enclosure.faces, .first = 3U},
        }};
        const auto& [texture, unit, scale, offset, first, lanes, weight, staggered] = rows[quantity];
        const auto beyond = [&](std::size_t axis) {
            const auto lower = std::span{domain.lower}[axis];
            const bool held = along(levels.front().cells, axis) == 1U || (lower == simulation_side_closed && std::span{domain.upper}[axis] == simulation_side_closed);
            return lower == simulation_side_periodic ? metal_wrap_mode_code_periodic : held ? metal_wrap_mode_code_clamp : metal_wrap_mode_code_black;
        };
        return texture != nil ? std::expected<field_volume, Failure>{field_volume{
                                    .volume = {.texture = (__bridge void*)texture, .content = field_picture_content_data, .slot = slot},
                                    .place = {.basis = field_basis_site},
                                    .extent = domain.size,
                                    .sides = {beyond(0U), beyond(1U), beyond(2U)},
                                    .unit = unit,
                                    .scale = scale,
                                    .offset = offset,
                                    .first = first,
                                    .lanes = lanes,
                                    .weight = weight,
                                    .staggered = staggered,
                                    .time = static_cast<float>(timeline.time())
                                }}
                              : failure(Cause::missing, "the scene of this fluid does not keep that quantity");
    };
    return valid({{.holds = quantity < simulation_quantities, .reason = "a quantity is one simulation_quantity lists"}}).and_then([&] {
        return scene != nullptr ? read() : failure(Cause::missing, "a fluid holds its quantities after it advanced");
    });
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto simulation_fluid_create(
    simulation_library* library, const simulation_domain* domain, const simulation_resolution* resolution, const simulation_fluid_scene* scene, simulation_fluid** fluid, void** error) noexcept
    -> scheduling_status {
    return reported(error, [&] {
        const auto device = library->device();
        const auto make = [&] {
            const auto coarse = resolved(*domain, resolution->cell);
            const auto fine = each_axis(coarse, [&](std::size_t length) { return length > 1U ? length * resolution->refinement : length; });
            const auto built = [&](MTLSize) {
                Storing storing{.device = device};
                const auto cells = [&](MTLSize extent) { return storing.image(volume(MTLPixelFormatR32Float, extent)); };
                auto levels = hierarchy(coarse) | std::views::transform([](MTLSize extent) static { return Level{.cells = extent}; }) | std::ranges::to<std::vector>();
                std::ranges::for_each(levels, [&](Level& level) { level.source = cells(level.cells); });
                std::ranges::for_each(levels | std::views::drop(1), [&](Level& level) { level.pressure = cells(level.cells); });
                const auto measures = storing.room<float>(simulation_measures, MTLResourceStorageModeShared);
                return std::move(storing.outcome).and_then([&] { return Transients::open(device, drafted(coarse, fine)); }).and_then([&](Transients drafts) {
                    auto created = std::make_unique<simulation_fluid>(simulation_fluid{
                        .library = *library,
                        .domain = *domain,
                        .resolution = *resolution,
                        .timeline = Timeline<Scene, Flow_state>{static_cast<double>(resolution->frame)},
                        .levels = std::move(levels),
                        .measures = measures,
                        .drafts = std::move(drafts)
                    });
                    return created->stored(created->standing, false, false).and_then([&] { return created->edit(*scene); }).transform([&] { *fluid = created.release(); });
                });
            };
            return allocatable(fine).and_then(built);
        };
        return valid({
                         bounded(*domain),
                         {.holds = resolution->cell > 0.0F && resolution->frame > 0.0F && std::isfinite(resolution->frame) && resolution->courant > 0.0F,
                             .reason = "the cell, frame and Courant number are above zero"},
                         {.holds = within(resolution->refinement, simulation_most_refinement), .reason = std::format("a refinement is 1 to {}", +simulation_most_refinement)},
                         {.holds = within(resolution->steps, simulation_most_steps), .reason = std::format("a frame takes 1 to {} steps", +simulation_most_steps)},
                         {.holds = within(resolution->cycles, simulation_most_cycles), .reason = std::format("a step takes 1 to {} multigrid cycles", +simulation_most_cycles)},
                         {.holds = resolution->solver <= simulation_solver_transform, .reason = "a resolution names a solver simulation_solver lists"},
                     })
            .and_then(make);
    });
}

auto simulation_fluid_edit(simulation_fluid* fluid, const simulation_fluid_scene* scene, void** error) noexcept -> scheduling_status {
    return reported(error, [&] { return fluid->edit(*scene); });
}

auto simulation_fluid_advance(simulation_fluid* fluid, double time, scheduling_pace pace, void** error) noexcept -> scheduling_status {
    return reported(error, [&] { return fluid->advance(time, pace); });
}

auto simulation_fluid_field_read(const simulation_fluid* fluid, simulation_quantity quantity, field_volume* volume, void** error) noexcept -> scheduling_status {
    return reported(error, [&] { return fluid->field(quantity, volume->volume.slot).transform([&](const field_volume& held) { *volume = held; }); });
}

auto simulation_fluid_destroy(simulation_fluid* _Nullable fluid) noexcept -> void { std::default_delete<simulation_fluid>{}(fluid); }
