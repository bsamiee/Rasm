#include "graphics/effects/simulation/fluids.hpp"

#include <functional>
#include <iterator>
#include <limits>
#include <numbers>
#include <numeric>
#include <tuple>

namespace {

using graphics::scheduling::Argument;
using graphics::scheduling::buffer;
using graphics::scheduling::bytes;
using graphics::scheduling::Cause;
using graphics::scheduling::contain;
using graphics::scheduling::each;
using graphics::scheduling::Failure;
using graphics::scheduling::failure;
using graphics::scheduling::filled;
using graphics::scheduling::Pass;
using graphics::scheduling::Range;
using graphics::scheduling::Schedule;
using graphics::scheduling::Shape;
using graphics::scheduling::target_of;
using graphics::scheduling::texture;
using graphics::scheduling::Transient;
using graphics::scheduling::Transients;
using graphics::scheduling::viewed;
using graphics::simulation::along;
using graphics::simulation::borrowed;
using graphics::simulation::bounded;
using graphics::simulation::Checkpoint;
using graphics::simulation::cleared;
using graphics::simulation::count_of;
using graphics::simulation::dimensions;
using graphics::simulation::Drive;
using graphics::simulation::each_axis;
using graphics::simulation::extent;
using graphics::simulation::flatten_passes;
using graphics::simulation::furnished;
using graphics::simulation::hierarchy;
using graphics::simulation::Level;
using graphics::simulation::Line;
using graphics::simulation::Multigrid;
using graphics::simulation::reported;
using graphics::simulation::resolved;
using graphics::simulation::Scene;
using graphics::simulation::Shapes;
using graphics::simulation::shapes;
using graphics::simulation::valid;
using graphics::simulation::volume;
using graphics::simulation::volumes;
using graphics::simulation::walled;
using graphics::simulation::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto bundle = 4UZ;
constexpr auto line_radix = 16UZ;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto copied(Schedule& schedule, const std::array<id<MTLTexture> _Nullable, 4>& from, const std::array<id<MTLTexture> _Nullable, 4>& into) -> std::expected<void, Failure> {
    return each(std::views::zip(from, into), [&](const auto& pair) {
        const auto& [source, target] = pair;
        return target == nil ? std::expected<void, Failure>{} : source != nil ? schedule.copy(source, target) : schedule.run(cleared(target));
    });
}

auto drives(const fluid_parameters& fluid, float frame, std::span<const fluid_source> sources, std::span<const fluid_obstacle> obstacles) -> std::vector<Drive> {
    const packed_float2 always{0.0F, std::numeric_limits<float>::infinity()};
    const auto length = [](packed_float3 way) static { return std::hypot(way.x, way.y, way.z); };
    const auto fed = [&](const fluid_source& source) {
        const auto lifted = std::abs(fluid.lift.x * source.quantity.x + fluid.lift.y * source.quantity.y + fluid.lift.z * source.quantity.z + fluid.lift.w * source.quantity.w);
        return Drive{.active = source.active, .speed = (source.push > 0.0F ? length(source.velocity) : 0.0F) + (source.rate > 0.0F ? frame * lifted : 0.0F)};
    };
    const auto moved = [&](const fluid_obstacle& obstacle) { return Drive{.active = always, .speed = length(obstacle.velocity) + length(obstacle.spin) * length(obstacle.shape.extent)}; };
    auto made = std::vector{Drive{.active = always, .speed = length(fluid.wind) + frame * fluid.turbulence}};
    made.append_range(sources | std::views::transform(fed));
    made.append_range(obstacles | std::views::transform(moved));
    return made;
}

}

// --- [SCENE]

auto simulation_fluid::change(const simulation_scene& next) -> std::expected<void, Failure> {
    const auto& [flow, air, _, sources, source_count, obstacles, obstacle_count, fuel, force] = next;
    const auto pushing = borrowed<>(force);
    const auto fed = viewed(sources, source_count);
    const auto patchy = [](const fluid_source& source) static { return !(source.variation > 0.0F) || (source.patch > 0.0F && source.patch_life > 0.0F); };
    return valid({
                     {.holds = force == nullptr || (pushing.textureType == MTLTextureType3D && flow.density > 0.0F), .reason = "a force is a volume texture on a fluid with density"},
                     {.holds = !(flow.turbulence > 0.0F) || (flow.eddy > 0.0F && flow.eddy_life > 0.0F), .reason = "turbulence states the size and life of its eddies"},
                     {.holds = std::ranges::all_of(fed, patchy), .reason = "a source that varies states the size and life of its patches"},
                     {.holds = fuel == nullptr || (fuel->heat_capacity > 0.0F && fuel->ignition > 0.0F && air.temperature > 0.0F && air.density > 0.0F && air.oxygen > 0.0F),
                         .reason = "fuel burns with a heat capacity and an ignition temperature, in air with temperature, density and oxygen"},
                 })
        .and_then([&] { return shapes(fed); })
        .and_then([&](Shapes feeding) {
            return shapes(viewed(obstacles, obstacle_count)).and_then([&](Shapes standing) {
                const bool solvable = resolution.solver != simulation_solver_transform || direct(standing);
                return valid({{.holds = solvable,
                                 .reason = std::format("the transform solves a flow without obstacles on lines of at most {} cells, half where one end alone is open", +pressure_longest_line)}})
                    .transform([&] {
                        scenes.insert_or_assign(frame,
                            std::make_shared<const Scene>(Scene{
                                .fluid = flow,
                                .air = air,
                                .fuel = fuel != nullptr ? std::optional{*fuel} : std::nullopt,
                                .force = pushing,
                                .sources = std::move(feeding),
                                .obstacles = std::move(standing),
                                .drives = drives(flow, resolution.frame, fed, viewed(obstacles, obstacle_count))
                            }));
                        scenes.erase(scenes.upper_bound(frame), scenes.end());
                        history.erase(history.upper_bound(frame), history.end());
                    });
            });
        });
}

auto simulation_fluid::entered(Schedule& schedule) -> std::expected<void, Failure> {
    const auto next = std::prev(scenes.upper_bound(frame))->second;
    const bool fenced = next->obstacles.count > 0U;
    const bool blank = !next->fuel || reaction == nil;
    const auto device = library.device();
    const auto fences = [&] {
        return flatten_passes(std::array{std::vector{walled(domain, next->obstacles, levels.front().faces, walls)}, Multigrid{.domain = domain, .fenced = true, .levels = levels}.coarsened()});
    };
    const auto entering = [&] { return flatten_passes(std::array{fenced ? fences() : std::vector<Pass>{}, reaction != nil && blank ? std::vector{cleared(reaction)} : std::vector<Pass>{}}); };
    const auto cells = levels.front().cells;
    const auto enter = [&] {
        return each(levels, [&](Level& level) { return furnished(device, level.faces, fenced, volume(MTLPixelFormatRGBA16Float, level.cells)); })
            .and_then([&] { return furnished(device, walls, fenced, volume(MTLPixelFormatRGBA16Float, cells)); })
            .and_then([&] { return furnished(device, vorticity, next->fluid.confinement > 0.0F, volume(MTLPixelFormatRGBA16Float, cells)); })
            .and_then([&] { return furnished(device, reaction, next->fuel.has_value(), volume(MTLPixelFormatRG16Float, extent(quantity))); })
            .and_then([&] { return schedule.run(entering()); });
    };
    return scene != next ? enter().transform([&] { scene = next; }) : std::expected<void, Failure>{};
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

auto simulation_fluid::direct(const Shapes& obstacles) const -> bool {
    const auto solved = lines();
    return obstacles.count == 0U && !solved.empty() && std::ranges::max(solved | std::views::transform(&Line::length)) <= pressure_longest_line;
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

auto simulation_fluid::stepped(Schedule& schedule, double time, float interval) -> std::expected<void, Failure> {
    const auto& [coarse, pressure, divergence, faces, drains] = levels.front();
    const auto& [fluid, air, fuel, force, sources, obstacles, _] = *scene;
    const auto fine = extent(quantity);
    const auto fence = open(0U);
    const Argument placed{
        .slot = 0U, .value = bytes(fluid_step{.domain = domain, .fluid = fluid, .time = static_cast<float>(time), .interval = interval, .sources = sources.count, .obstacles = obstacles.count})
    };
    const auto velocity_draft = drafts.texture(0U);
    const auto projected = drafts.texture(1U);
    const auto rates = drafts.texture(2U);
    const auto pass = [&](const char* kernel, MTLSize grid, std::vector<id<MTLTexture> _Nullable> textures, double weight = 1.0) {
        return Pass{.kernel = {.name = kernel}, .grid = grid, .textures = std::move(textures), .arguments = {placed}, .weight = weight};
    };
    const auto fed = [&](Pass fields, std::size_t taps) {
        fields.arguments.push_back({.slot = 1U, .value = sources.records});
        fields.reached = sources.fields;
        fields.weight = static_cast<double>(taps + sources.count);
        return fields;
    };
    const auto burned = [&](const combustion_fuel& burning) {
        const combustion_step step{.fuel = burning, .ambient_temperature = air.temperature, .ambient_density = air.density, .ambient_oxygen = air.oxygen, .interval = interval};
        return Pass{.kernel = {.name = "combustion"}, .grid = fine, .textures = {quantity, reaction, quantity_next}, .arguments = {{.slot = 0U, .value = bytes(step)}}};
    };
    const auto curl = fluid.confinement > 0.0F ? vorticity : nil;
    auto solved = resolution.solver != simulation_solver_multigrid && direct(obstacles)
                      ? transformed()
                      : flatten_passes(std::views::indices(resolution.cycles)
                                       | std::views::transform([&](std::uint32_t) { return Multigrid{.domain = domain, .fenced = obstacles.count > 0U, .levels = levels}.cycled(0U, true); }));
    std::vector<Pass> passes{};
    passes.reserve(solved.size() + 7U + static_cast<std::size_t>(curl != nil) + static_cast<std::size_t>(fuel.has_value()));
    passes.append_range(filled(curl).transform([&](id<MTLTexture> target) { return pass("fluid_vorticity", coarse, {target, velocity}); }));
    passes.push_back(fed(pass("fluid_forces", coarse, {acceleration, velocity, curl, quantity, fuel ? reaction : nil, force}), count_of(fine) / count_of(coarse)));
    passes.push_back(pass("fluid_velocity_predict", coarse, {velocity_draft, velocity, fence}));
    passes.push_back(pass("fluid_velocity", coarse, {projected, velocity, fence, velocity_draft, acceleration}));
    passes.push_back(pass("fluid_divergence", coarse, {divergence, projected, fence, walls, acceleration}));
    passes.append_range(solved | std::views::as_rvalue);
    passes.push_back(pass("fluid_project", coarse, {velocity, projected, pressure, fence, walls}));
    passes.push_back(pass("fluid_quantity_rates", fine, {rates, velocity, fence, projected, pressure}, 6.0));
    passes.push_back(fed(pass("fluid_quantity", fine, {quantity_next, quantity, velocity, fence, rates, projected, pressure}), 6U));
    passes.append_range(fuel.transform(burned));
    return schedule.run(passes).transform([&] { std::tie(quantity, quantity_next) = fuel ? std::pair{quantity, quantity_next} : std::pair{quantity_next, quantity}; });
}

auto simulation_fluid::driven(double start) const -> float {
    const auto& cells = levels.front().cells;
    const auto narrowest = std::ranges::min(std::views::indices(3UZ) | std::views::transform([&](std::size_t axis) {
        return along(cells, axis) > 1U ? dimensions(domain)[axis] / static_cast<float>(along(cells, axis)) : std::numeric_limits<float>::infinity();
    }));
    const auto met = [&](const Drive& drive) {
        const bool active = static_cast<double>(drive.active.x) < start + static_cast<double>(resolution.frame) && start < static_cast<double>(drive.active.y);
        return active ? drive.speed / narrowest : 0.0F;
    };
    return std::ranges::fold_left(scene->drives | std::views::transform(met), 0.0F, [](float held, float next) static { return std::fmax(held, next); });
}

auto simulation_fluid::framed(Schedule& schedule) -> std::expected<void, Failure> {
    const auto start = static_cast<double>(frame) * static_cast<double>(resolution.frame);
    std::optional<std::array<id<MTLTexture> _Nullable, 4>> spare;
    return schedule
        .finish([&] {
            return entered(schedule)
                .and_then([&] {
                    spare = spared(frame + 1U);
                    const auto crossed = std::fmax(speed, driven(start)) * static_cast<float>(resolution.refinement) * resolution.frame;
                    const auto steps = static_cast<std::uint32_t>(std::clamp(std::ceil(crossed / resolution.courant), 1.0F, static_cast<float>(resolution.steps)));
                    const auto interval = resolution.frame / static_cast<float>(steps);
                    return each(std::views::indices(steps), [&](std::uint32_t step) { return stepped(schedule, start + step * static_cast<double>(interval), interval); });
                })
                .and_then([&] { return schedule.fill(Range{.buffer = fastest}); })
                .and_then([&] {
                    const fluid_step coming{.domain = domain, .interval = resolution.frame};
                    return schedule.run(Pass{
                        .kernel = {.name = "fluid_speed"},
                        .grid = levels.front().cells,
                        .textures = {velocity, acceleration, quantity, scene->fuel ? reaction : nil, levels.front().pressure},
                        .arguments = {{.slot = 0U, .value = bytes(coming)}, {.slot = 1U, .value = Range{.buffer = fastest}}},
                        .weight = static_cast<double>(count_of(extent(quantity))) / static_cast<double>(count_of(levels.front().cells))
                    });
                })
                .and_then([&] { return spare ? copied(schedule, state(), *spare) : std::expected<void, Failure>{}; });
        })
        .and_then([&] {
            const auto measured = *static_cast<const float*>(fastest.contents);
            return std::isfinite(measured) ? std::expected<float, Failure>{measured} : failure(Cause::diverged, "the flow grew without bound");
        })
        .transform([&](float measured) {
            speed = measured;
            ++frame;
            std::ranges::for_each(spare, [&](const std::array<id<MTLTexture> _Nullable, 4>& kept) { history.emplace(frame, Checkpoint{.speed = speed, .state = kept}); });
        });
}

// --- [HISTORY]

auto simulation_fluid::spared(std::uint64_t next) -> std::optional<std::array<id<MTLTexture> _Nullable, 4>> {
    const auto kept = state();
    const auto room = resolution.history / std::ranges::fold_left(kept | std::views::transform([](id<MTLTexture> _Nullable held) static { return held.allocatedSize; }), 1UZ, std::plus{});
    const bool full = room > 0U && history.size() >= room && next % spacing == 0U && !history.contains(next);
    spacing *= full ? 2U : 1U;
    std::erase_if(history, [&](const auto& held) { return held.first % spacing != 0U; });
    const auto made = [&]->std::optional<std::array<id<MTLTexture> _Nullable, 4>> {
        std::array<id<MTLTexture> _Nullable, 4> copies{};
        const auto copy = [&](std::size_t at) {
            return kept[at] != nil ? texture(library.device(), volume(kept[at].pixelFormat, extent(kept[at]))).transform([&](id<MTLTexture> held) { copies[at] = held; })
                                   : std::expected<void, Failure>{};
        };
        return each(std::views::indices(kept.size()), copy) ? std::optional{copies} : std::nullopt;
    };
    return history.size() < room && next % spacing == 0U && !history.contains(next) ? made() : std::nullopt;
}

auto simulation_fluid::recalled(Schedule& schedule, std::uint64_t target) -> std::expected<void, Failure> {
    const auto later = history.upper_bound(target);
    const auto kept = later != history.begin() ? std::optional{*std::prev(later)} : std::nullopt;
    const auto nearest = kept ? kept->first : 0U;
    const bool stands = scene != nullptr && nearest <= frame && frame <= target;
    const auto restored = [&] {
        return schedule.finish([&] { return (kept ? copied(schedule, kept->second.state, state()) : copied(schedule, {}, state())); }).transform([&] {
            frame = nearest;
            speed = kept ? kept->second.speed : 0.0F;
            scene.reset();
        });
    };
    return stands ? std::expected<void, Failure>{} : restored();
}

auto simulation_fluid::advance(double time) -> std::expected<void, Failure> {
    const auto wanted = std::round(std::max(time, 0.0) / static_cast<double>(resolution.frame));
    const auto reached = [&] -> std::expected<void, Failure> {
        const auto target = static_cast<std::uint64_t>(wanted);
        auto schedule = library.schedule();
        return schedule.finish([&] {
            return recalled(schedule, target).and_then([&] { return each(std::views::iota(frame, target), [&](std::uint64_t) { return framed(schedule); }); }).and_then([&] {
                return entered(schedule);
            });
        });
    };
    return valid({{.holds = wanted < std::exp2(std::numeric_limits<double>::digits), .reason = "a time is a finite number of frames"}}).and_then([&] {
        return contain(reached).transform_error([&](Failure cause) {
            scene.reset();
            return cause;
        });
    });
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto simulation_fluid_create(simulation_library* library,
    const simulation_domain* domain,
    const simulation_resolution* resolution,
    const simulation_scene* scene,
    simulation_fluid** fluid,
    const simulation_error** error) noexcept -> simulation_status {
    return reported(target_of(error), [&] {
        const auto device = library->device();
        const auto make = [&] {
            const auto coarse = resolved(*domain, resolution->cell);
            const auto fine = each_axis(coarse, [&](std::size_t length) { return length > 1U ? length * resolution->refinement : length; });
            const auto flow = volume(MTLPixelFormatRGBA16Float, coarse);
            const auto matter = volume(MTLPixelFormatRGBA16Float, fine);
            std::vector<Level> levels{};
            return each(hierarchy(coarse), [&](MTLSize cells) {
                const auto level = volume(MTLPixelFormatR32Float, cells);
                return volumes(device, std::array{level, level}).transform([&](const auto& made) { levels.push_back({.cells = cells, .pressure = made[0], .source = made[1], .faces = nil}); });
            }).and_then([&] {
                  return volumes(device, std::array{flow, flow, matter, matter});
              }).and_then([&](const auto& made) {
                return Transients::open(device,
                    std::array{
                        Transient{.content = flow, .alive = {.first = 0U, .last = 1U}},
                        Transient{.content = flow, .alive = {.first = 1U, .last = 4U}},
                        Transient{.content = volume(MTLPixelFormatR32Float, fine), .alive = {.first = 3U, .last = 4U}}
                    })
                    .and_then([&](Transients drafts) {
                        return buffer(device, sizeof(float), MTLResourceStorageModeShared).and_then([&](id<MTLBuffer> fastest) {
                            auto created = std::make_unique<simulation_fluid>(simulation_fluid{
                                .library = *library,
                                .domain = *domain,
                                .resolution = *resolution,
                                .levels = std::move(levels),
                                .velocity = made[0],
                                .acceleration = made[1],
                                .quantity = made[2],
                                .quantity_next = made[3],
                                .fastest = fastest,
                                .drafts = std::move(drafts)
                            });
                            return created->change(*scene).transform([&] { *fluid = created.release(); });
                        });
                    });
            });
        };
        return valid({
                         bounded(*domain),
                         {.holds = resolution->cell > 0.0F && resolution->frame > 0.0F && std::isfinite(resolution->frame) && resolution->courant > 0.0F,
                             .reason = "the cell, frame and Courant number are above zero"},
                         {.holds = within(resolution->refinement, fluid_most_refinement), .reason = std::format("a refinement is 1 to {}", +fluid_most_refinement)},
                         {.holds = within(resolution->steps, simulation_most_steps), .reason = std::format("a frame takes 1 to {} steps", +simulation_most_steps)},
                         {.holds = within(resolution->cycles, simulation_most_cycles), .reason = std::format("a step takes 1 to {} multigrid cycles", +simulation_most_cycles)},
                         {.holds = resolution->solver <= simulation_solver_transform, .reason = "a resolution names a solver simulation_solver lists"},
                     })
            .and_then(make);
    });
}

auto simulation_fluid_change(simulation_fluid* fluid, const simulation_scene* scene, const simulation_error** error) noexcept -> simulation_status {
    return reported(target_of(error), [&] { return fluid->change(*scene); });
}

auto simulation_fluid_advance(simulation_fluid* fluid, double time, const simulation_error** error) noexcept -> simulation_status {
    return reported(target_of(error), [&] { return fluid->advance(time); });
}

auto simulation_fluid_time_read(const simulation_fluid* fluid) noexcept -> double { return static_cast<double>(fluid->frame) * static_cast<double>(fluid->resolution.frame); }

auto simulation_fluid_field_read(const simulation_fluid* fluid, simulation_field field) noexcept -> void* _Nullable {
    const auto fields = [&] {
        return std::array<id<MTLTexture> _Nullable, 5>{fluid->velocity, fluid->levels.front().pressure, fluid->quantity, fluid->scene->fuel ? fluid->reaction : nil, fluid->open(0U)};
    };
    return fluid->scene != nullptr && field <= simulation_field_openness ? (__bridge void*)fields()[field] : nullptr;
}

auto simulation_fluid_destroy(simulation_fluid* _Nullable fluid) noexcept -> void { std::default_delete<simulation_fluid>{}(fluid); }
