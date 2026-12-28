#include "scene.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <numbers>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/parameters/vectors.h"
#include "fronts.h"
#include "graphics/scheduling/ordering.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/fields/star_crack.h"
#include "graphics/shading/kernel.h"
#include "shatter.h"

namespace graphics::effects {

namespace {

using scheduling::any_size;
using scheduling::as_role;
using scheduling::buffer;
using scheduling::memory;
using scheduling::Plan;
using scheduling::Reads;
using scheduling::Record;
using scheduling::Resource;
using scheduling::standing_whole;
using scheduling::within;
using scheduling::within_limits;

// --- [TYPES] ---------------------------------------------------------------------------

struct Sheet {
    const char* function{};
    float weight{};
    std::vector<Record> records{};
};

struct Window {
    simd_float2 origin;
    simd_float2 extent;

    static auto of(const effect_transition_frame& frame, const scheduling_request& request) -> Window {
        const simd_float2 output{static_cast<float>(request.width), static_cast<float>(request.height)};
        const auto stated = [&] -> Window { return {.origin = {output.x * frame.window.x, output.y * frame.window.y}, .extent = {output.x * frame.window.z, output.y * frame.window.w}}; };
        const auto held = frame.window.z > 0.0F && frame.window.w > 0.0F ? stated() : Window{.origin = {0.0F, 0.0F}, .extent = output};
        return frame.mirrored != 0U ? Window{.origin = {output.x - held.origin.x - held.extent.x, held.origin.y}, .extent = held.extent} : held;
    }
};

struct Shard_count {
    std::uint32_t asked;
    std::uint32_t held;
};

struct Breakage {
    effect_transition_scene still;
    effect_transition_shatter settings;
    effect_transition_shard_grid grid;
    std::uint32_t struck;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TIMING]

auto crossing(const effect_transition_scene& scene, float width, float height) -> float {
    const auto& wipe = scene.wipe;
    const auto side = scene.frame.side > 0.0F ? scene.frame.side : 1.0F;
    const auto unit = side / std::min(width, height);
    const auto at = [&](float across, float down) {
        const auto x = (across - wipe.center.x) * width * unit;
        const auto y = (down - wipe.center.y) * height * unit;
        const auto radius = std::hypot(x, y);
        const auto facing = [&] {
            constexpr auto pi = std::numbers::pi_v<float>;
            const auto turn = (std::atan2(y, x) - wipe.angle) / (2.0F * pi);
            const auto sector = (turn - std::floor(turn)) * wipe.corners;
            const auto angle = std::abs(sector - std::round(sector)) * (2.0F * pi) / wipe.corners;
            return std::cos(angle) - (wipe.corners > 2.0F ? wipe.inset * std::sin(angle) / std::tan(pi / wipe.corners) : 0.0F);
        };
        return radius * (wipe.corners > 0.0F ? facing() : 1.0F);
    };
    const auto [first, last] = std::ranges::minmax(std::array{at(0.0F, 0.0F), at(1.0F, 0.0F), at(0.0F, 1.0F), at(1.0F, 1.0F)});
    const auto span = std::ranges::fold_left(std::span{scene.fronts} | std::views::take(scene.front_count), Front_span{}, &Front_span::including);
    const auto travel = scene.front_count > 0U ? span.crossing() : scene.timing.stagger;
    const auto distance = (last - std::min(first, 0.0F)) / std::max(1.0F, wipe.repeats);
    return travel > 0.0F && distance > 0.0F ? distance / (wipe.speed * travel) : scene.timing.seconds;
}

// --- [COST]

template <typename Geometry>
auto weight(const effect_transition_scene& scene) -> float {
    const std::array delays{scene.timing.delay.x, scene.timing.delay.y, scene.timing.delay.z};
    const auto channels = std::ranges::max(delays) > std::ranges::min(delays) ? 3U : 1U;
    const auto fronted = scene.front_count > 0U ? static_cast<float>(effect_transition_scene::visits) / static_cast<float>(Geometry::visits) : 0.0F;
    const auto taps = std::clamp<std::uint32_t>(scene.frame.taps, Geometry::least_taps, effect_transition_limit_taps);
    return (1.0F + fronted) * static_cast<float>(channels * taps) / static_cast<float>(Geometry::least_taps);
}

auto marched(const effect_transition_camera& camera) -> float {
    const auto depths = 2U * (std::min<std::uint32_t>(camera.steps, effect_transition_limit_steps) + 1U);
    return camera.parallax.x == 0.0F && camera.parallax.y == 0.0F && camera.defocus == 0.0F ? 1.0F : 1.0F + static_cast<float>(depths) / static_cast<float>(effect_transition_scene::visits);
}

// --- [SHEETS]

auto sheet(const effect_transition& transition) -> Sheet {
    const auto& scene = transition.scene;
    const auto stated = [&]<typename Geometry>(
                            const char* function, const Geometry& geometry) { return Sheet{.function = function, .weight = weight<Geometry>(scene), .records = {Record{scene}, Record{geometry}}}; };
    switch (transition.geometry) {
    case effect_transition_geometry_flat:
        return {.function = "effect_transition_flat", .weight = weight<effect_transition_scene>(scene) * marched(scene.camera), .records = {Record{scene}}};
    case effect_transition_geometry_prisms:
        return stated("effect_transition_prisms", transition.prisms);
    case effect_transition_geometry_panels:
        return stated("effect_transition_panels", transition.panels);
    case effect_transition_geometry_page:
        return stated("effect_transition_page", transition.page);
    case effect_transition_geometry_curtain:
        return stated("effect_transition_curtain", transition.curtain);
    case effect_transition_geometry_melt:
        return stated("effect_transition_melt", transition.melt);
    case effect_transition_geometry_genie:
        return stated("effect_transition_genie", transition.genie);
    case effect_transition_geometry_container:
        return stated("effect_transition_container", transition.container);
    case effect_transition_geometry_shatter:
        return stated("effect_shatter_picture", transition.shatter);
    }
    __builtin_verbose_trap("effect_transition_geometry", "a transition has a geometry no case names");
}

// --- [BREAKAGE]

auto broken(const effect_transition& transition, const scheduling_request& request) -> std::expected<Breakage, scheduling_refusal> {
    constexpr auto widest = 0.45F;
    constexpr auto ring_length = 1.5F;
    const auto& scene = transition.scene;
    const auto [origin, extent] = Window::of(scene.frame, request);
    auto settings = transition.shatter;
    auto& cracks = settings.cracks;
    const auto side = scene.frame.side > 0.0F ? scene.frame.side : 1.0F;
    const auto unit = 0.5F * side / std::min(extent.x, extent.y);
    const auto reach = std::hypot((unit * extent.x) + std::abs(cracks.center.x), (unit * extent.y) + std::abs(cracks.center.y));
    const auto duration = scene.timing.seconds * (settings.time_scale > 0.0F ? settings.time_scale : 1.0F);
    const auto opening = field_star_crack_opening(&cracks);
    const auto parts = [&](std::uint32_t radials) {
        const auto octave = [&](float distance) { return std::log(std::max(distance / cracks.first, 1.0F)) / std::log(cracks.growth); };
        const auto slant = std::cos(std::numbers::pi_v<float> * std::min(opening / static_cast<float>(radials), widest));
        const auto bands = std::floor(octave(reach / slant)) + 1.0F;
        const auto forks = std::views::indices(cracks.forking > 0.0F ? cracks.forks : 0U) | std::views::transform([&](std::uint32_t level) {
            const auto apex = cracks.forking * static_cast<float>(radials) / (2.0F * std::numbers::pi_v<float>)*std::exp2(static_cast<float>(level) - 0.5F);
            return std::exp2(static_cast<float>(level)) * ((2.0F * std::max(bands - std::floor(octave(apex)), 0.0F)) + 3.0F);
        });
        return static_cast<std::uint32_t>(static_cast<float>(radials) * std::ranges::fold_left(forks, (2.0F * bands) + 1.0F, std::plus{}));
    };
    const auto counted = [&] -> std::expected<Shard_count, scheduling_refusal> {
        const auto fewest = std::ceil(opening / widest);
        const auto most = std::ranges::fold_left(std::views::iota(1U, std::uint32_t{field_star_crack_radials} + 1U), 0U, [&](std::uint32_t held, std::uint32_t radials) {
            return parts(radials) <= effect_transition_limit_shards ? radials : held;
        });
        const auto length = settings.energy / (settings.toughness * std::max(scene.stock.thickness, 0x1p-10F * side));
        const auto made = std::max(std::min(std::round(length / ((1.0F + ring_length) * reach)), static_cast<float>(most)), fewest);
        cracks.radials = cracks.radials > 0U ? cracks.radials : static_cast<std::uint32_t>(made);
        return within("shatter.cracks.radials", cracks.radials, fewest, most).transform([&] { return Shard_count{.asked = field_star_crack_pieces(&cracks, reach), .held = parts(cracks.radials)}; });
    };
    const auto around_blow = [&] {
        return within("shatter.cracks.length", cracks.length, 0.0F, 0.0F)
            .and_then([&] { return within_limits(settings, cracks.unevenness, cracks.forks, cracks.first, cracks.growth, settings.toughness); })
            .and_then(counted);
    };
    const auto around_sites = [&] {
        return within_limits(settings, settings.sites, settings.evenness, settings.concentration).transform([&] {
            return Shard_count{.asked = settings.sites * effect_transition_limit_parts, .held = settings.sites + (settings.sites / 2U)};
        });
    };
    const auto planned = [&](const Shard_count& shards) -> std::expected<Breakage, scheduling_refusal> {
        const auto meetings = std::uint32_t{effect_transition_limit_meetings} / (shards.held * shards.held);
        const auto most = settings.bounce > 0.0F ? std::min(meetings, std::uint32_t{effect_transition_limit_steps}) : std::uint32_t{effect_transition_limit_steps};
        return within("shatter.steps", settings.steps, 1.0F, most).transform([&] {
            Breakage breakage{
                .still = scene,
                .settings = settings,
                .grid =
                    {.extent = extent,
                        .origin = origin,
                        .pieces = shards.asked,
                        .count = shards.held,
                        .across = (request.width + effect_transition_limit_tile - 1U) / effect_transition_limit_tile,
                        .stand = 0.0F,
                        .duration = duration,
                        .pace = settings.crack_speed > 0.0F ? 1.0F / settings.crack_speed : settings.rupture * duration / reach},
                .struck = settings.bounce > 0.0F ? static_cast<std::uint32_t>(scene.timing.progress * static_cast<float>(settings.steps)) : 0U
            };
            breakage.still.frame.index = 0U;
            breakage.still.timing.progress = 0.0F;
            breakage.still.timing.rate = 0.0F;
            return breakage;
        });
    };
    return scheduling::includes(request.held, effect_transition_role_labels) ? planned({.asked = 0U, .held = effect_transition_limit_shards})
                                                                             : (settings.sites > 0U ? around_sites() : around_blow()).and_then(planned);
}

auto stand_at(const Breakage& breakage, std::uint32_t strikes) -> effect_transition_shard_grid {
    auto grid = breakage.grid;
    grid.stand = static_cast<float>(strikes) * grid.duration / static_cast<float>(breakage.settings.steps);
    return grid;
}

auto over_shards(scheduling_pass pass, const Breakage& breakage) -> scheduling_pass {
    std::ranges::copy(std::array{breakage.grid.count, 1U, 1U}, std::begin(pass.grid));
    pass.cut = scheduling_axis_flags_x;
    return pass;
}

auto shattered(Plan& plan, const Breakage& breakage, scheduling_pass pass, Reads reads) -> void {
    const auto& [still, settings, grid, struck] = breakage;
    const auto shards = buffer(std::uint64_t{grid.count} * sizeof(effect_transition_shard));
    const auto poses = buffer(std::uint64_t{grid.count} * sizeof(effect_transition_shard_pose));
    const std::vector records{Record{still}, Record{settings}, Record{grid}};
    const auto labeled = [&](Plan& made) {
        constexpr auto rows = std::uint32_t{shading_grid_longest_side};
        const auto labels = made.required(effect_transition_role_labels, standing_whole(any_size(made.picture(scheduling_format_any))));
        const auto bodies = made.scratch(buffer(std::uint64_t{grid.count} * sizeof(effect_transition_label), true));
        const auto lines = made.scratch(scheduling::counts(rows));
        made.update({.function = "effect_shatter_labels", .grid = {rows, 1U, 1U}, .cut = scheduling_axis_flags_x}, std::array{bodies, lines}, {.resources = {labels}});
        const auto starts = scheduling::summed(made, lines, rows);
        const auto parts = made.scratch(buffer(shards.bytes, true));
        const auto motion = made.scratch(buffer(poses.bytes, true));
        made.update(
            {.function = "effect_shatter_outlines", .grid = {rows, 1U, 1U}, .cut = scheduling_axis_flags_x}, std::array{parts, motion}, {.resources = {bodies, starts, labels}, .records = records});
        return std::array{parts, motion};
    };
    const auto scattered = [&](Plan& made) {
        const auto density = settings.sites > 0U ? made.supplied(effect_transition_role_density, standing_whole(any_size(made.picture(scheduling_format_any)))) : Resource::none;
        const auto counts = made.run(
            {.function = "effect_shatter_counts", .grid = {grid.pieces, 1U, 1U}, .cut = scheduling_axis_flags_x}, scheduling::counts(grid.pieces), {.resources = {density}, .records = records});
        const auto sums = scheduling::summed(made, counts, grid.pieces);
        const auto parts = made.run(
            over_shards({.function = "effect_shatter_pieces"}, breakage), std::array{shards, poses}, {.resources = {scheduling::kept(made, sums, grid.pieces), sums, density}, .records = records});
        return std::array{parts[0], parts[1]};
    };
    const auto fallen = [&](Plan& made) { return grid.pieces == 0U ? labeled(made) : scattered(made); };
    const auto together = std::ranges::all_of(std::array{effect_transition_role_shards, effect_transition_role_poses}, [&](auto role) { return plan.wants(role) && !plan.holds(role); });
    const auto shared = together ? fallen(plan) : std::array{Resource::none, Resource::none};
    const auto pieces = plan.prepared(effect_transition_role_shards, shards, [&](Plan& made) { return made.delivered(effect_transition_role_shards, together ? shared[0] : fallen(made)[0]); });
    const auto standing = plan.prepared(effect_transition_role_poses, poses, [&](Plan& made) {
        const auto first = together ? shared : fallen(made);
        const auto step = over_shards({.function = "effect_shatter_step", .weight = static_cast<float>(grid.count)}, breakage);
        return made.delivered(effect_transition_role_poses, std::ranges::fold_left(std::views::indices(struck), first[1], [&](Resource held, std::uint32_t strike) {
            return made.run(step, poses, {.resources = {held, first[0]}, .records = {Record{still}, Record{settings}, Record{stand_at(breakage, strike)}}});
        }));
    });

    const auto words = (grid.count + effect_transition_limit_lanes - 1U) / effect_transition_limit_lanes;
    const auto down = (plan.picture(scheduling_format_any).extent[1] + effect_transition_limit_tile - 1U) / effect_transition_limit_tile;
    const auto& scene = reads.records[0];
    const Record moment{stand_at(breakage, struck)};
    const auto tiles = plan.run({.function = "effect_shatter_tiles", .grid = {grid.across, down, words}, .cut = scheduling_axis_flags_all},
        buffer(std::uint64_t{grid.across} * down * words * sizeof(std::uint32_t)),
        {.resources = {standing, pieces}, .records = {scene, Record{settings}, moment}});
    std::vector<scheduling_argument> arguments{};
    const auto bind = [&](scheduling_access access) { return [&, access](Resource resource) { arguments.push_back(plan.bound(arguments, resource, access)); }; };
    bind(scheduling_access_written)(plan.result(effect_transition_role_picture, plan.picture(scheduling_format_any)));
    std::ranges::for_each(reads.resources, bind(scheduling_access_read));
    std::ranges::for_each(std::array{pieces, standing, tiles}, bind(scheduling_access_read));
    arguments.push_back(memory(0U, std::uint64_t{grid.count} * sizeof(effect_transition_shard_layer)));
    plan.add(pass, std::move(arguments), {.records = {scene, Record{settings}, moment}});
}

// --- [PLAN]

auto planned(const effect_transition& transition, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& scene = transition.scene;
    const auto shatters = transition.geometry == effect_transition_geometry_shatter;
    const auto checked = shatters ? broken(transition, request) : std::expected<Breakage, scheduling_refusal>{};
    return checked.transform([&](const Breakage& breakage) {
        Plan plan{request, effect_transition_role_picture};
        const auto drawn = sheet(transition);
        const auto image = plan.picture(scheduling_format_any);
        Reads reads{
            .resources = std::views::iota(std::uint32_t{effect_transition_role_first}, std::uint32_t{effect_transition_role_shards}) | std::views::transform([&](std::uint32_t role) {
                return plan.supplied(role, standing_whole(any_size(image)));
            }) | std::ranges::to<std::vector>(),
            .records = drawn.records
        };
        plan.output({.function = "effect_transition_arrival"},
            as_role(effect_transition_role_arrival, plan.picture(scheduling_format_rgba32_float)),
            {.resources = reads.resources, .records = {Record{scene}}});
        constexpr auto lanes = std::uint32_t{effect_transition_limit_lanes};
        const auto whole = scheduling_pass{.grid = {request.width, request.height, 1U}, .unit = scheduling_unit_groups, .group = {lanes, 1U, 1U}, .cut = scheduling_axis_flags_all};
        auto pass = shatters ? whole : scheduling_pass{};
        const auto film = plan.holds(effect_transition_role_transmitted);
        const auto through = transition.geometry == effect_transition_geometry_flat && (film || plan.holds(effect_transition_role_played));
        const auto exposed = [&] {
            reads.resources.push_back(plan.required(film ? effect_transition_role_transmitted : effect_transition_role_played, standing_whole(any_size(image))));
            return film ? "effect_transition_film" : "effect_transition_tape";
        };
        pass.function = through ? exposed() : drawn.function;
        pass.weight = drawn.weight;
        shatters ? shattered(plan, breakage, pass, std::move(reads)) : plan.output(pass, as_role(effect_transition_role_picture, image), reads);
        return plan;
    });
}

}

// --- [INTERFACE]

extern "C" auto effect_transition_duration(const effect_transition_scene* scene, float width, float height) noexcept -> float {
    return scene->wipe.speed > 0.0F && scene->wipe.cell <= 0.0F ? crossing(*scene, width, height) : scene->timing.seconds;
}

extern "C" auto effect_transition_plan(const effect_transition* transition, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    const auto extent = Window::of(transition->scene.frame, *request).extent;
    auto timed = *transition;
    timed.scene.timing.seconds = effect_transition_duration(&timed.scene, extent.x, extent.y);
    return scheduling::stated([&] { return planned(timed, *request); }, storage, size, refusal);
}

}
