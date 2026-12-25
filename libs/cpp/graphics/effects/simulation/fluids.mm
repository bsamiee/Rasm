#include "graphics/effects/simulation/fluids.hpp"

#include <functional>
#include <iterator>
#include <limits>
#include <numbers>
#include <numeric>
#include <tuple>

#include "graphics/effects/simulation/pressure.h"

namespace {

using graphics::scheduling::Argument;
using graphics::scheduling::buffer;
using graphics::scheduling::bytes;
using graphics::scheduling::Cause;
using graphics::scheduling::contain;
using graphics::scheduling::each;
using graphics::scheduling::Failure;
using graphics::scheduling::failure;
using graphics::scheduling::Outcome;
using graphics::scheduling::Pass;
using graphics::scheduling::Range;
using graphics::scheduling::Schedule;
using graphics::scheduling::Shape;
using graphics::scheduling::texture;
using graphics::scheduling::Transient;
using graphics::scheduling::Transients;
using graphics::simulation::along;
using graphics::simulation::borrowed;
using graphics::simulation::bounded;
using graphics::simulation::Checkpoint;
using graphics::simulation::cleared;
using graphics::simulation::Drive;
using graphics::simulation::dimensions;
using graphics::simulation::each_axis;
using graphics::simulation::extent;
using graphics::simulation::Level;
using graphics::simulation::Line;
using graphics::simulation::reported;
using graphics::simulation::resolved;
using graphics::simulation::Scene;
using graphics::simulation::Shapes;
using graphics::simulation::shapes;
using graphics::simulation::Spectrum;
using graphics::simulation::valid;
using graphics::simulation::viewed;
using graphics::simulation::volume;
using graphics::simulation::volumes;
using graphics::simulation::walled;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto carried = MTLPixelFormatRGBA16Float;
constexpr auto bundle = 4UZ;
constexpr auto line_radix = 16UZ;

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto count_of(MTLSize cells) -> std::size_t { return cells.width * cells.height * cells.depth; }

constexpr auto longest_of(MTLSize cells) -> std::size_t { return std::max({cells.width, cells.height, cells.depth}); }

auto hierarchy(MTLSize finest) -> std::vector<MTLSize> {
    const auto halved = [finest](std::size_t level) {
        return each_axis(finest, [level](std::size_t length) { return length >> std::min(level, static_cast<std::size_t>(std::max(std::countr_zero(length), 1) - 1)); });
    };
    const auto bottom = [&](std::size_t level) { return count_of(halved(level)) <= pressure_bottom_cells && 2U * longest_of(halved(level)) <= pressure_most_sweeps; };
    const auto last = *std::ranges::find_if(std::views::indices(static_cast<std::size_t>(std::bit_width(longest_of(finest)))), bottom);
    return std::views::indices(last + 1U) | std::views::transform(halved) | std::ranges::to<std::vector>();
}

constexpr auto within(std::uint32_t count, std::uint32_t most) -> bool { return count > 0U && count <= most; }

auto joined(std::ranges::input_range auto&& parts) -> std::vector<Pass> { return std::forward<decltype(parts)>(parts) | std::views::join | std::ranges::to<std::vector>(); }

auto copied(Schedule& schedule, const std::array<id<MTLTexture> _Nullable, 4>& from, const std::array<id<MTLTexture> _Nullable, 4>& into) -> Outcome<> {
    return each(std::views::zip(from, into), [&](const auto& pair) {
        const auto& [source, target] = pair;
        return target == nil ? Outcome<>{} : source != nil ? schedule.copy(source, target) : schedule.run(cleared(target));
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

auto simulation_fluid::change(const simulation_scene& next) -> Outcome<> {
    const auto& [flow, air, _, sources, source_count, obstacles, obstacle_count, fuel, force] = next;
    const id<MTLTexture> pushing = borrowed<id<MTLTexture>>(force);
    const auto fed = viewed(sources, std::min<std::size_t>(source_count, fluid_most_sources));
    const auto patchy = [](const fluid_source& source) static { return !(source.variation > 0.0F) || (source.patch > 0.0F && source.patch_life > 0.0F); };
    return valid({
                     {force == nullptr || (pushing.textureType == MTLTextureType3D && flow.density > 0.0F), "a force is a volume texture on a fluid with density"},
                     {!(flow.turbulence > 0.0F) || (flow.eddy > 0.0F && flow.eddy_life > 0.0F), "turbulence states the size and life of its eddies"},
                     {std::ranges::all_of(fed, patchy), "a source that varies states the size and life of its patches"},
                     {fuel == nullptr || (fuel->heat_capacity > 0.0F && fuel->ignition > 0.0F && air.temperature > 0.0F && air.density > 0.0F && air.oxygen > 0.0F),
                         "fuel burns with a heat capacity and an ignition temperature, in air with temperature, density and oxygen"},
                 })
        .and_then([&] { return shapes(sources, source_count); })
        .and_then([&](Shapes feeding) {
            return shapes(obstacles, obstacle_count).and_then([&](Shapes standing) {
                const bool solvable = resolution.solver != simulation_solver_transform || direct(standing);
                return valid({{solvable, std::format("the transform solves a flow without obstacles on lines of at most {} cells, half where one end alone is open", +pressure_longest_line)}}).transform([&] {
                    scenes.insert_or_assign(frame,
                        std::make_shared<const Scene>(Scene{
                            .fluid = flow, .air = air, .fuel = fuel != nullptr ? std::optional{*fuel} : std::nullopt, .force = pushing, .sources = std::move(feeding), .obstacles = std::move(standing), .drives = drives(flow, resolution.frame, fed, viewed(obstacles, obstacle_count))
                        }));
                    scenes.erase(scenes.upper_bound(frame), scenes.end());
                    history.erase(history.upper_bound(frame), history.end());
                });
            });
        });
}

auto simulation_fluid::entered(Schedule& schedule) -> Outcome<> {
    const auto next = std::prev(scenes.upper_bound(frame))->second;
    const bool fenced = next->obstacles.count > 0U;
    const bool blank = !next->fuel || reaction == nil;
    const auto furnished = [&](id<MTLTexture> _Nullable __strong& held, bool wanted, MTLPixelFormat format, MTLSize cells) {
        return wanted && held == nil ? texture(library.device(), volume(format, cells)).transform([&](id<MTLTexture> made) { held = made; }) : Outcome<>{};
    };
    const auto coarsened = [](const Level& coarse, const Level& fine) static { return Pass{.kernel = {"pressure_faces"}, .grid = coarse.cells, .textures = {coarse.faces, fine.faces}}; };
    const auto fences = [&] {
        const auto coarser = std::views::zip_transform(coarsened, levels | std::views::drop(1), levels) | std::ranges::to<std::vector>();
        return joined(std::array{std::vector{walled(domain, next->obstacles, levels.front().faces, walls)}, coarser});
    };
    const auto entering = [&] { return joined(std::array{fenced ? fences() : std::vector<Pass>{}, reaction != nil && blank ? std::vector{cleared(reaction)} : std::vector<Pass>{}}); };
    const auto cells = levels.front().cells;
    const auto enter = [&] {
        return each(levels, [&](Level& level) { return furnished(level.faces, fenced, carried, level.cells); })
            .and_then([&] { return furnished(walls, fenced, carried, cells); })
            .and_then([&] { return furnished(vorticity, next->fluid.confinement > 0.0F, carried, cells); })
            .and_then([&] { return furnished(reaction, next->fuel.has_value(), MTLPixelFormatRG16Float, extent(quantity)); })
            .and_then([&] { return schedule.run(entering()); });
    };
    return std::exchange(scene, next) != next ? enter() : Outcome<>{};
}

// --- [PRESSURE]

auto simulation_fluid::lines() const -> std::vector<Line> {
    const std::span lower{domain.lower};
    const std::span upper{domain.upper};
    const auto& cells = levels.front().cells;
    return std::views::indices(3UZ) | std::views::filter([&](std::size_t axis) { return along(cells, axis) > 1U; })
           | std::views::transform([&](std::size_t axis) { return Line{.axis = axis, .length = along(cells, axis) * (lower[axis] == upper[axis] ? 1U : 2U)}; }) | std::ranges::to<std::vector>();
}

auto simulation_fluid::direct(const Shapes& obstacles) const -> bool {
    const auto solved = lines();
    return obstacles.count == 0U && !solved.empty() && std::ranges::max(solved | std::views::transform(&Line::length)) <= pressure_longest_line;
}

auto simulation_fluid::cycled(std::size_t level, bool guessed) const -> std::vector<Pass> {
    const auto& [cells, held, wanted, faces] = levels[level];
    const auto below = level + 1U;
    const auto sweep = [&](std::uint32_t parity, bool blank, bool corrected) {
        return Pass{
            .kernel = {"pressure_relax", {{pressure_constant_blank, blank}, {pressure_constant_corrected, corrected}}},
            .grid = {(cells.width + 1U) / 2U, cells.height, cells.depth},
            .textures = {held, wanted, open(level), corrected ? levels[below].pressure : nil},
            .arguments = {{0U, bytes(pressure_sweep{.domain = domain, .parity = parity})}}
        };
    };
    const auto bottom = [&] {
        const auto longest = longest_of(cells);
        const auto slowest = std::sin(std::numbers::pi / static_cast<double>(longest + 1U));
        const pressure_bottom_solve solve{.domain = domain, .sweeps = static_cast<std::uint32_t>(2U * longest), .relaxation = static_cast<float>(2.0 / (1.0 + slowest))};
        const MTLSize lanes{pressure_bottom_lanes, 1U, 1U};
        const auto relaxed = static_cast<double>(solve.sweeps * count_of(cells));
        return std::vector{Pass{
            .kernel = {"pressure_bottom"},
            .grid = lanes,
            .textures = {held, wanted, open(level)},
            .arguments = {{0U, bytes(solve)}},
            .group = lanes,
            .weight = relaxed / static_cast<double>(lanes.width),
            .whole = true
        }};
    };
    const auto descend = [&] {
        const Pass restriction{.kernel = {"pressure_restrict"}, .grid = levels[below].cells, .textures = {levels[below].source, held, wanted, open(level)}, .arguments = {{0U, bytes(domain)}}};
        return joined(std::array{std::vector{sweep(0U, !guessed, false), sweep(1U, false, false), restriction}, cycled(below, false), std::vector{sweep(0U, false, true), sweep(1U, false, false)}});
    };
    return below == levels.size() ? bottom() : descend();
}

auto simulation_fluid::transformed() const -> std::vector<Pass> {
    const auto& [cells, held, wanted, faces] = levels.front();
    const auto forward = lines();
    const auto legs = 2U * forward.size() - 1U;
    const auto place = [&](std::size_t leg) { return (legs - leg) % 2U == 0U ? held : wanted; };
    return std::views::indices(legs) | std::views::transform([&](std::size_t leg) {
        const auto [axis, length] = forward[std::min(leg, legs - 1U - leg)];
        const auto rows = (along(cells, axis == 0U ? 1U : 0U) + bundle - 1U) / bundle * along(cells, axis == 2U ? 1U : 2U);
        const auto lanes = std::max(length / line_radix, 1UZ);
        const auto grouped = std::clamp(pressure_longest_line / std::max(length, line_radix), 1UZ, rows);
        return Pass{
            .kernel = {"pressure_transform",
                {{pressure_constant_axis, static_cast<std::uint32_t>(axis)},
                    {pressure_constant_cells, static_cast<std::uint32_t>(along(cells, axis))},
                    {pressure_constant_forward, leg < forward.size()},
                    {pressure_constant_inverse, leg + 1U >= forward.size()}}},
            .grid = {lanes, rows, 1U},
            .textures = {place(leg + 1U), place(leg)},
            .arguments = {{0U, bytes(domain)}},
            .group = MTLSize{lanes, grouped, 1U},
            .scratch = 2U * length * grouped * sizeof(simd_float4)
        };
    }) | std::ranges::to<std::vector>();
}

// --- [STEPS]

auto simulation_fluid::stepped(Schedule& schedule, double time, float interval) -> Outcome<> {
    const auto& [coarse, pressure, divergence, faces] = levels.front();
    const auto& [fluid, air, fuel, force, sources, obstacles, _] = *scene;
    const auto fine = extent(quantity);
    const auto fence = open(0U);
    const Argument placed{0U, bytes(fluid_step{.domain = domain, .fluid = fluid, .time = static_cast<float>(time), .interval = interval, .sources = sources.count, .obstacles = obstacles.count})};
    const auto velocity_draft = drafts.texture(0U);
    const auto projected = drafts.texture(1U);
    const auto quantity_draft = drafts.texture(2U);
    const auto pass = [&](const char* kernel, MTLSize grid, std::vector<id<MTLTexture> _Nullable> textures) {
        return Pass{.kernel = {kernel}, .grid = grid, .textures = std::move(textures), .arguments = {placed}};
    };
    const auto fed = [&](Pass fields, std::size_t taps) {
        fields.arguments.emplace_back(1U, sources.records);
        fields.reached = sources.fields;
        fields.weight = static_cast<double>(taps + sources.count);
        return fields;
    };
    const auto burned = [&](const combustion_fuel& burning) {
        const combustion_step step{.fuel = burning, .ambient_temperature = air.temperature, .ambient_density = air.density, .ambient_oxygen = air.oxygen, .interval = interval};
        return std::vector{Pass{.kernel = {"combustion"}, .grid = fine, .textures = {quantity, reaction, quantity_next}, .arguments = {{0U, bytes(step)}}}};
    };
    const std::vector moved{
        fed(pass("fluid_forces", coarse, {acceleration, velocity, vorticity, quantity, fuel ? reaction : nil, force}), count_of(fine) / count_of(coarse)),
        pass("fluid_velocity_predict", coarse, {velocity_draft, velocity, fence}),
        pass("fluid_velocity", coarse, {projected, velocity, fence, velocity_draft, acceleration}),
        pass("fluid_divergence", coarse, {divergence, projected, fence, walls, acceleration})
    };
    const std::vector settled{
        pass("fluid_project", coarse, {velocity, projected, pressure, fence, walls}),
        pass("fluid_quantity_predict", fine, {quantity_draft, quantity, velocity, fence}),
        fed(pass("fluid_quantity", fine, {quantity_next, quantity, velocity, fence, quantity_draft}), 1U)
    };
    const auto turned = fluid.confinement > 0.0F ? std::vector{pass("fluid_vorticity", coarse, {vorticity, velocity})} : std::vector<Pass>{};
    const auto solved = resolution.solver != simulation_solver_multigrid && direct(obstacles)
                            ? transformed()
                            : joined(std::views::indices(resolution.cycles) | std::views::transform([&](std::uint32_t) { return cycled(0U, true); }));
    return schedule.run(joined(std::array{turned, moved, solved, settled, fuel.transform(burned).value_or(std::vector<Pass>{})})).transform([&] {
        std::tie(quantity, quantity_next) = fuel ? std::pair{quantity, quantity_next} : std::pair{quantity_next, quantity};
    });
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

auto simulation_fluid::framed(Schedule& schedule) -> Outcome<> {
    const auto start = static_cast<double>(frame) * static_cast<double>(resolution.frame);
    const auto spare = spared(frame + 1U);
    return entered(schedule)
        .and_then([&] {
            const auto steps = static_cast<std::uint32_t>(std::clamp(std::ceil(std::fmax(speed, driven(start)) * resolution.frame / resolution.courant), 1.0F, static_cast<float>(resolution.steps)));
            const auto interval = resolution.frame / static_cast<float>(steps);
            return each(std::views::indices(steps), [&](std::uint32_t step) { return stepped(schedule, start + step * static_cast<double>(interval), interval); });
        })
        .and_then([&] { return schedule.fill(Range{fastest}); })
        .and_then([&] {
            const fluid_step coming{.domain = domain, .interval = resolution.frame};
            return schedule.run(Pass{.kernel = {"fluid_speed"}, .grid = levels.front().cells, .textures = {velocity, acceleration}, .arguments = {{0U, bytes(coming)}, {1U, Range{fastest}}}});
        })
        .and_then([&] { return spare ? copied(schedule, state(), *spare) : Outcome<>{}; })
        .and_then([&] { return schedule.finish(); })
        .and_then([&]() -> Outcome<> {
            speed = *static_cast<const float*>(fastest.contents);
            return std::isfinite(speed) ? Outcome<>{} : failure(Cause::failed, "the flow grew without bound");
        })
        .transform([&] {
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
    const auto made = [&] -> std::optional<std::array<id<MTLTexture> _Nullable, 4>> {
        std::array<id<MTLTexture> _Nullable, 4> copies{};
        const auto copy = [&](std::size_t at) {
            return kept[at] != nil ? texture(library.device(), volume(kept[at].pixelFormat, extent(kept[at]))).transform([&](id<MTLTexture> held) { copies[at] = held; }) : Outcome<>{};
        };
        return each(std::views::indices(kept.size()), copy) ? std::optional{copies} : std::nullopt;
    };
    return history.size() < room && next % spacing == 0U && !history.contains(next) ? made() : std::nullopt;
}

auto simulation_fluid::recalled(Schedule& schedule, std::uint64_t target) -> Outcome<> {
    const auto later = history.upper_bound(target);
    const auto kept = later != history.begin() ? std::optional{*std::prev(later)} : std::nullopt;
    const auto nearest = kept ? kept->first : 0U;
    const bool stands = scene != nullptr && nearest <= frame && frame <= target;
    const auto restored = [&] {
        frame = nearest;
        speed = kept ? kept->second.speed : 0.0F;
        return kept ? copied(schedule, kept->second.state, state()) : copied(schedule, {}, state());
    };
    return stands ? Outcome<>{} : restored();
}

auto simulation_fluid::advance(double time) -> Outcome<> {
    const auto wanted = std::round(std::max(time, 0.0) / static_cast<double>(resolution.frame));
    const auto reached = [&]() -> Outcome<> {
        const auto target = static_cast<std::uint64_t>(wanted);
        auto schedule = library.schedule();
        return recalled(schedule, target)
            .and_then([&] { return each(std::views::iota(frame, target), [&](std::uint64_t) { return framed(schedule); }); })
            .and_then([&] { return entered(schedule); })
            .and_then([&] { return schedule.finish(); });
    };
    return valid({{wanted < std::exp2(std::numeric_limits<double>::digits), "a time is a finite number of frames"}}).and_then([&] {
        return contain(reached).transform_error([&](Failure cause) {
            scene.reset();
            return cause;
        });
    });
}

// --- [DRAWING]

auto simulation_fluid::draw(const fire_layer& layer, const simulation_drawing& drawing) -> Outcome<> {
    const auto image = [](void* _Nullable held) static { return borrowed<id<MTLTexture>>(held); };
    const auto radiance = image(drawing.radiance);
    const auto table = [&](Schedule& schedule) -> Outcome<id<MTLTexture>> {
        const auto made = [&] {
            const MTLSize cells{fire_spectrum_temperatures, 2U, 1U};
            return texture(library.device(), Shape{.format = MTLPixelFormatRGBA32Float, .extent = cells}).and_then([&](id<MTLTexture> rows) {
                return schedule.run(Pass{.kernel = {"fire_spectrum"}, .grid = cells, .textures = {rows}, .arguments = {{0U, bytes(layer.medium)}}}).transform([&] { return rows; });
            });
        };
        return spectrum && bytes(spectrum->medium) == bytes(layer.medium) ? Outcome<id<MTLTexture>>{spectrum->table} : made();
    };
    const auto drawn = [&] {
        const auto fine = extent(quantity);
        const auto block = std::bit_ceil(std::max(longest_of(fine) / drawing.light_cells, 1UZ));
        const auto coarse = each_axis(fine, [&](std::size_t length) { return length / std::gcd(length, block); });
        const auto light = volume(MTLPixelFormatRGBA32Float, coarse);
        return volumes(library.device(), std::array{light, light, volume(carried, coarse)}).and_then([&](const auto& made) {
            const auto& [blocks, fluence, depths] = made;
            auto schedule = library.schedule();
            return table(schedule).and_then([&](id<MTLTexture> rows) {
                auto placed = layer;
                placed.domain = domain;
                const MTLSize picture{radiance.width, radiance.height, 1U};
                const auto hot = scene->fuel ? reaction : nil;
                const auto pass = [&](const char* kernel, MTLSize grid, std::vector<id<MTLTexture> _Nullable> textures, std::size_t taps, std::optional<MTLSize> group = std::nullopt) {
                    return Pass{.kernel = {kernel}, .grid = grid, .textures = std::move(textures), .arguments = {{0U, bytes(placed)}}, .group = group, .weight = static_cast<double>(taps)};
                };
                const std::vector lit{
                    pass("fire_radiance", coarse, {blocks, quantity, hot, rows}, count_of(fine) / count_of(coarse)),
                    pass("fire_illumination", coarse, {fluence, depths, blocks, quantity, hot, rows}, std::min<std::size_t>(count_of(coarse), fire_most_emitters) * std::clamp<std::size_t>(layer.shadow_samples, 1U, fire_most_block_samples), MTLSize{4U, 4U, 2U}),
                    pass("fire_volume", picture, {radiance, image(drawing.transmission), image(drawing.depth), quantity, hot, rows, fluence, depths}, layer.march.samples)
                };
                const auto bent = [&] { return std::vector{pass("fire_haze", picture, {image(drawing.deflection), nil, image(drawing.depth), quantity}, layer.march.samples)}; };
                const auto haze = drawing.deflection != nullptr ? bent() : std::vector<Pass>{};
                return schedule.run(joined(std::array{lit, haze})).and_then([&] { return schedule.finish(); }).transform([&] { spectrum = Spectrum{.medium = layer.medium, .table = rows}; });
            });
        });
    };
    return valid({
                     {scene != nullptr, "a fluid is drawn after it advanced"},
                     {within(drawing.light_cells, simulation_most_light_cells), std::format("light crosses 1 to {} cells along the longest side", +simulation_most_light_cells)},
                     {longest_of(extent(quantity)) <= std::size_t{fire_most_light_block} * drawing.light_cells, std::format("one light cell averages at most {} cells of the fluid along an axis", +fire_most_light_block)},
                     {layer.shadow_samples <= fire_most_shadow_samples, std::format("a shadow takes at most {} samples", +fire_most_shadow_samples)},
                     {within(layer.march.samples, metal_march_most_samples), std::format("a ray takes 1 to {} samples", +metal_march_most_samples)},
                     {layer.march.octaves <= metal_march_most_octaves, std::format("scattered light spreads over at most {} octaves", +metal_march_most_octaves)},
                 })
        .and_then(drawn);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto simulation_fluid_create(simulation_library* library,
    const simulation_domain* domain,
    const simulation_resolution* resolution,
    const simulation_scene* scene,
    simulation_fluid** fluid,
    const simulation_error** error) noexcept -> simulation_status {
    return reported(error, [&] {
        const auto device = library->device();
        const auto make = [&] {
            const auto coarse = resolved(*domain, resolution->cell);
            const auto fine = each_axis(coarse, [&](std::size_t length) { return length > 1U ? length * resolution->refinement : length; });
            const auto flow = volume(carried, coarse);
            const auto matter = volume(carried, fine);
            std::vector<Level> levels{};
            return each(hierarchy(coarse), [&](MTLSize cells) {
                const auto level = volume(MTLPixelFormatR32Float, cells);
                return volumes(device, std::array{level, level}).transform([&](const auto& made) { levels.push_back({.cells = cells, .pressure = made[0], .source = made[1], .faces = nil}); });
            }).and_then([&] { return volumes(device, std::array{flow, flow, matter, matter}); }).and_then([&](const auto& made) {
                return Transients::open(device, std::array{Transient{.content = flow, .alive = {0U, 1U}}, Transient{.content = flow, .alive = {1U, 2U}}, Transient{.content = matter, .alive = {3U, 4U}}}).and_then([&](Transients drafts) {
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
                         {resolution->cell > 0.0F && resolution->frame > 0.0F && std::isfinite(resolution->frame) && resolution->courant > 0.0F, "the cell, frame and Courant number are above zero"},
                         {within(resolution->refinement, fluid_most_refinement), std::format("a refinement is 1 to {}", +fluid_most_refinement)},
                         {within(resolution->steps, simulation_most_steps), std::format("a frame takes 1 to {} steps", +simulation_most_steps)},
                         {within(resolution->cycles, simulation_most_cycles), std::format("a step takes 1 to {} multigrid cycles", +simulation_most_cycles)},
                         {resolution->solver <= simulation_solver_transform, "a resolution names a solver simulation_solver lists"},
                     })
            .and_then(make);
    });
}

auto simulation_fluid_change(simulation_fluid* fluid, const simulation_scene* scene, const simulation_error** error) noexcept -> simulation_status {
    return reported(error, [&] { return fluid->change(*scene); });
}

auto simulation_fluid_advance(simulation_fluid* fluid, double time, const simulation_error** error) noexcept -> simulation_status {
    const auto status = reported(error, [&] { return fluid->advance(time); });
    return status == simulation_status_failed && !std::isfinite(fluid->speed) ? simulation_status_diverged : status;
}

auto simulation_fluid_time_read(const simulation_fluid* fluid) noexcept -> double { return static_cast<double>(fluid->frame) * static_cast<double>(fluid->resolution.frame); }

auto simulation_fluid_field_read(const simulation_fluid* fluid, simulation_field field) noexcept -> void* _Nullable {
    const auto fields = [&] { return std::array<id<MTLTexture> _Nullable, 5>{fluid->velocity, fluid->levels.front().pressure, fluid->quantity, fluid->scene->fuel ? fluid->reaction : nil, fluid->open(0U)}; };
    return fluid->scene != nullptr && field <= simulation_field_openness ? (__bridge void*)fields()[field] : nullptr;
}

auto simulation_fluid_draw(simulation_fluid* fluid, const fire_layer* layer, const simulation_drawing* drawing, const simulation_error** error) noexcept -> simulation_status {
    return reported(error, [&] { return fluid->draw(*layer, *drawing); });
}

auto simulation_fluid_destroy(simulation_fluid* _Nullable fluid) noexcept -> void { delete fluid; }
