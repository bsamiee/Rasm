#include "history.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <numbers>
#include <optional>
#include <ranges>
#include <tuple>
#include <utility>
#include <vector>

#include "graphics/scheduling/limits.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/camera.h"
#include "graphics/shading/motion.h"

#include "accumulation.h"

namespace graphics::reconstruction {

namespace {

using scheduling::any_size;
using scheduling::as_role;
using scheduling::buffer;
using scheduling::constant;
using scheduling::Control_name;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::Kept;
using scheduling::Plan;
using scheduling::Record;
using scheduling::Resource;
using scheduling::storage;
using scheduling::texture;
using scheduling::within;
using scheduling::within_limits;

// --- [TYPES] ---------------------------------------------------------------------------

struct Albedos {
    Resource diffuse{};
    Resource specular{};
};

struct Moved {
    Resource picture{};
    shading_motion_field field{shading_motion_field_frame};
};

struct Drawn {
    Resource light{};
    Moved motion{};
    Albedos albedos{};
    Resource reflected{};
};

struct Gathered {
    Resource light{};
    Resource state{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto only(bool needed, Resource picture) -> Resource { return needed ? picture : Resource::none; }

auto rests(const reconstruction_frame_motion& view) -> bool {
    constexpr auto pose = [](const shading_camera_pose& camera) static {
        constexpr auto values = [](const auto& record) static { return std::bit_cast<std::array<float, sizeof(record) / sizeof(float)>>(record); };
        const auto& [kind, width, height, center, size, factor, sweep, panini, distortion] = camera.lens;
        return std::tuple{kind, width, height, values(camera.view_to_world), values(center), values(size), factor, sweep, values(panini), values(distortion)};
    };
    return view.objects == 0U && pose(view.current.camera) == pose(view.previous);
}

auto weighed(reconstruction_accumulation settings, float half_life, float frames) -> reconstruction_accumulation {
    const auto longest = settings.interval > 0.0F ? settings.interval * std::numbers::ln2_v<float> * frames : half_life;
    settings.half_life = std::min({settings.half_life, half_life, longest});
    return settings;
}

auto planned(const reconstruction_frame_history& history, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto rounds = std::min(history.rounds, static_cast<std::uint32_t>(std::bit_width(std::max({request.width, request.height, 1U}) - 1U)));
    const auto least = rounds == 0U ? 0.0 : scheduling::least_normal;
    return every(within_limits(history, history.frames, history.antialiasing), within("settled", double{history.settled}, least, greatest_finite)).transform([&] {
        Plan plan{request, reconstruction_history_role_picture};
        const auto image = plan.picture(scheduling_format_any);
        const auto kept = [&](reconstruction_history_role role) {
            const auto stored = history.frames > 64.0F ? scheduling_format_rgba32_float : scheduling_format_rgba16_float;
            return plan.kept(role, as_role(role, plan.picture(stored)), any_size(as_role(role, image)));
        };
        const auto outlines = as_role(reconstruction_history_role_surface, plan.picture(scheduling_format_rg32_uint));
        const auto surface = plan.kept(reconstruction_history_role_surface, outlines, any_size(outlines));
        const auto light = plan.required(reconstruction_history_role_light, image);
        const auto depth = plan.required(reconstruction_history_role_depth, image);
        const auto normal = plan.supplied(reconstruction_history_role_normal);
        const auto reflected = plan.supplied(reconstruction_history_role_reflected);
        const Albedos albedos{.diffuse = plan.supplied(reconstruction_history_role_diffuse_albedo), .specular = plan.supplied(reconstruction_history_role_specular_albedo)};
        const auto identifiers = plan.supplied(reconstruction_history_role_identifiers);
        const auto objects = plan.supplied(reconstruction_history_role_objects, buffer(sizeof(reconstruction_object_motion) * std::uint64_t{history.view.objects}));
        const auto changes = plan.supplied(reconstruction_history_role_changes);
        const auto roughness = plan.supplied(reconstruction_history_role_roughness);
        const auto reflections = plan.supplied(reconstruction_history_role_reflections);
        const bool parts = reflected != Resource::none;
        const auto between = plan.picture(scheduling_format_rgba16_float);

        const auto moved = [&](bool reflects, const Albedos& compared, Resource output, Resource reactive) {
            const bool stated = objects != Resource::none && identifiers != Resource::none;
            std::vector arguments{
                texture(0U, output, scheduling_access_written),
                texture(1U, depth),
                texture(2U, only(stated, identifiers)),
                texture(3U, reactive, reactive != Resource::none ? scheduling_access_written : scheduling_access_read),
                texture(4U, only(reflects, normal)),
                texture(5U, only(reflects, roughness)),
                texture(6U, only(reflects, reflections)),
                texture(7U, changes),
                texture(8U, only(reflects, compared.diffuse)),
                texture(9U, only(reflects, compared.specular))
            };
            arguments.insert(arguments.end(), stated ? 1UZ : 0UZ, storage(1U, objects));
            plan.add({.function = "reconstruction_frame_motion", .grid = {request.width, request.height, 1U}, .cut = scheduling_axis_flags_all},
                std::move(arguments),
                {.records = {Record{history.view}}, .constants = {constant(reconstruction_frame_motion_constant_objects, stated)}});
            return Moved{.picture = output};
        };
        const auto supplied_motion = plan.supplied(reconstruction_history_role_motion);
        const bool still = rests(history.view) && changes == Resource::none && supplied_motion == Resource::none;
        const auto reactive = plan.wanted(reconstruction_history_role_reactive, plan.picture(scheduling_format_r16_float));
        const bool computes = (supplied_motion == Resource::none && (!still || plan.wants(reconstruction_history_role_motion))) || reactive != Resource::none;
        const bool reflects = !parts && albedos.diffuse != Resource::none && albedos.specular != Resource::none && reflections != Resource::none;
        const auto found = computes ? moved(reflects, albedos, plan.result(reconstruction_history_role_motion, between), reactive) : Moved{};
        const auto motion = supplied_motion != Resource::none ? Moved{.picture = supplied_motion, .field = history.motion} : still ? Moved{} : found;

        const auto accumulation = weighed(history.accumulation, history.accumulation.half_life, history.frames);
        const auto gathered = [&](const reconstruction_accumulation& settings, const Drawn& drawn, const Kept& mean, const Kept& state, Resource outline) {
            const bool carries = settings.half_life > 0.0F && mean.previous != Resource::none && surface.previous != Resource::none;
            plan.update({.function = "history_accumulate", .grid = {request.width, request.height, 1U}, .cut = scheduling_axis_flags_all},
                std::array{mean.next, state.next, outline},
                {.resources =
                        {drawn.light,
                            only(carries, drawn.motion.picture),
                            depth,
                            only(carries || outline != Resource::none, normal),
                            only(carries, mean.previous),
                            only(carries, state.previous),
                            only(carries, surface.previous),
                            drawn.albedos.diffuse,
                            drawn.albedos.specular,
                            drawn.reflected},
                    .records = {Record{settings}, Record{history.view.current.depth}, Record{drawn.motion.field}}},
                scheduling_access_written);
            return Gathered{.light = mean.next, .state = state.next};
        };

        const auto smoothed = [&](const Gathered& first, const scheduling_resource& finished) {
            return std::ranges::fold_left(std::views::indices(rounds), first, [&](const Gathered& held, std::uint32_t round) {
                const bool last = round + 1U == rounds;
                const auto made = plan.run({.function = "history_filter"},
                    std::array{last ? finished : between, last ? scheduling_resource{} : between},
                    {.resources = {held.light, held.state, surface.next}, .records = {Record{history.accumulation}, Record{history.settled}, Record{1U << round}}});
                return Gathered{.light = made.front(), .state = made.back()};
            }).light;
        };
        const auto cleaned = [&](const Drawn& drawn, std::array<reconstruction_history_role, 2> pairs, Resource outline, const scheduling_resource& finished) {
            return smoothed(gathered(accumulation, drawn, kept(pairs[0]), kept(pairs[1]), outline), finished);
        };

        const auto averages = history.antialiasing > 0.0F ? std::optional{weighed(accumulation, history.antialiasing, history.frames)} : std::nullopt;
        const bool composes = parts || albedos.diffuse != Resource::none || albedos.specular != Resource::none || (rounds == 0U && !averages);
        const auto finished = as_role(reconstruction_history_role_picture, image);
        const auto shown = averages ? between : finished;
        const auto divided = parts ? Albedos{.diffuse = albedos.diffuse} : albedos;
        const auto mirrored = [&] {
            const bool traced = history.view.current.camera.lens.width != 0U && !still;
            const auto follow = traced ? moved(reflections != Resource::none, {}, plan.scratch(between), Resource::none) : motion;
            const Drawn drawn{.light = reflected, .motion = follow, .albedos = {.specular = albedos.specular}};
            return cleaned(drawn, {reconstruction_history_role_reflected_mean, reconstruction_history_role_reflected_state}, Resource::none, between);
        };
        const auto lit = cleaned({.light = light, .motion = motion, .albedos = divided, .reflected = reflected},
            {reconstruction_history_role_mean, reconstruction_history_role_state},
            surface.next,
            composes ? between : shown);
        const auto images = parts ? mirrored() : Resource::none;
        const auto drawn = composes ? plan.run({.function = "history_compose"}, shown, {.resources = {lit, divided.diffuse, divided.specular, images, only(parts, albedos.specular)}}) : lit;
        std::ranges::for_each(averages, [&](reconstruction_accumulation settings) {
            settings.certainty = std::numeric_limits<float>::infinity();
            const auto mean =
                gathered(settings, {.light = drawn, .motion = motion}, kept(reconstruction_history_role_antialiased), kept(reconstruction_history_role_antialiased_state), Resource::none);
            plan.output({.function = "history_compose"}, finished, {.resources = {mean.light, Resource::none, Resource::none, Resource::none, Resource::none}});
        });
        return plan;
    });
}

auto planned(reconstruction_refinement refinement, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto part = refinement.part.width != 0U && refinement.part.height != 0U ? refinement.part : reconstruction_region{.width = request.width, .height = request.height};
    refinement.part = part;
    const auto inside = [](Control_name control, std::uint32_t first, std::uint32_t length, std::uint32_t whole) static { return within(control, std::uint64_t{first} + length, 1.0, whole); };
    return every(within_limits(refinement), inside("part.width", part.x, part.width, request.width), inside("part.height", part.y, part.height, request.height)).transform([&] {
        Plan plan{request, reconstruction_refinement_role_picture};
        const auto drawn = any_size(plan.picture(scheduling_format_any));
        const auto light = plan.supplied(reconstruction_refinement_role_light, drawn);
        const auto moving = plan.required(reconstruction_refinement_role_moving, drawn);
        const auto held = as_role(reconstruction_refinement_role_gathered, scheduling::plane(scheduling_format_rgba32_uint, part.width, part.height));
        const auto gathered = light != Resource::none ? plan.kept(reconstruction_refinement_role_gathered, held) : Kept{};
        plan.update({.function = "reconstruction_refine", .grid = {part.width, part.height, 1U}, .origin = {part.x, part.y, 0U}, .cut = scheduling_axis_flags_all},
            std::array{plan.result(reconstruction_refinement_role_picture, plan.picture(scheduling_format_any)), gathered.next},
            {.resources = {moving, light, only(refinement.frame != 0U, gathered.previous)}, .records = {Record{refinement}}},
            scheduling_access_written);
        return plan;
    });
}

}

SCHEDULING_PLAN(reconstruction_history, reconstruction_frame_history, history)
SCHEDULING_PLAN(reconstruction_refinement, reconstruction_refinement, refinement)

}
