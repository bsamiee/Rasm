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
#include <span>
#include <utility>
#include <vector>

#include "accumulation.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/camera.h"
#include "graphics/shading/motion.h"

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
using scheduling::within;
using scheduling::within_limits;

// --- [TYPES] ---------------------------------------------------------------------------

struct Albedos {
    Resource diffuse{};
    Resource specular{};
};

struct Mirror {
    Resource roughness{};
    Resource reflections{};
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

auto reaching_rounds(const reconstruction_frame_history& history, const scheduling_request& request) -> std::uint32_t {
    return std::min(history.rounds, static_cast<std::uint32_t>(std::bit_width(std::max({request.width, request.height, 1U}) - 1U)));
}

auto carried(const reconstruction_frame_history& history, std::uint32_t rounds) -> std::expected<void, scheduling_refusal> {
    const auto least = rounds == 0U ? 0.0 : double{std::numeric_limits<float>::min()};
    return every(within_limits(history, history.frames, history.antialiasing), within("settled", double{history.settled}, least, greatest_finite));
}

auto rests(const reconstruction_frame_motion& view) -> bool {
    const auto bytes = [](const shading_camera_pose& camera) static { return std::as_bytes(std::span{&camera, 1UZ}); };
    return view.objects == 0U && std::ranges::equal(bytes(view.current.camera), bytes(view.previous));
}

auto weighed(reconstruction_accumulation settings, float half_life, float frames) -> reconstruction_accumulation {
    const auto longest = settings.interval > 0.0F ? settings.interval * std::numbers::ln2_v<float> * frames : half_life;
    settings.half_life = std::min({settings.half_life, half_life, longest});
    return settings;
}

auto planned(const reconstruction_frame_history& history, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto rounds = reaching_rounds(history, request);
    return carried(history, rounds).transform([&] {
        Plan plan{request, reconstruction_history_role_picture};
        const auto image = [&](scheduling_format format, std::uint32_t role = 0U) {
            auto content = plan.picture(format);
            content.role = role;
            return content;
        };
        const auto supplied = [&](reconstruction_history_role role) { return plan.supplied(role, image(scheduling_format_any)); };
        const auto kept = [&](reconstruction_history_role pair, reconstruction_history_role role) {
            const auto stored = history.frames > 64.0F ? scheduling_format_rgba32_float : scheduling_format_rgba16_float;
            return plan.kept(pair, image(stored, role), any_size(image(scheduling_format_any, role)));
        };
        const auto outlines = image(scheduling_format_rg32_uint, reconstruction_history_role_surface);
        const auto surface = plan.kept(reconstruction_history_role_surface, outlines, any_size(outlines));
        const auto light = plan.required(reconstruction_history_role_light, image(scheduling_format_any));
        const auto depth = plan.required(reconstruction_history_role_depth, image(scheduling_format_any));
        const auto normal = supplied(reconstruction_history_role_normal);
        const auto reflected = supplied(reconstruction_history_role_reflected);
        const Albedos albedos{.diffuse = supplied(reconstruction_history_role_diffuse_albedo), .specular = supplied(reconstruction_history_role_specular_albedo)};
        const auto identifiers = supplied(reconstruction_history_role_identifiers);
        const auto objects = plan.supplied(reconstruction_history_role_objects, buffer(sizeof(reconstruction_object_motion) * std::uint64_t{history.view.objects}));
        const auto changes = supplied(reconstruction_history_role_changes);
        const Mirror mirror{.roughness = supplied(reconstruction_history_role_roughness), .reflections = supplied(reconstruction_history_role_reflections)};
        const bool parts = reflected != Resource::none;
        const auto between = image(scheduling_format_rgba16_float);

        // --- [MOTION]

        const auto moved = [&](const Mirror& seen, const Albedos& compared, Resource output, Resource reactive) {
            const bool stated = objects != Resource::none && identifiers != Resource::none;
            const std::array pictures{output, depth, identifiers, reactive, normal, seen.roughness, seen.reflections, changes, compared.diffuse, compared.specular};
            std::vector<scheduling_argument> arguments{};
            std::ranges::for_each(pictures, [&](Resource picture) {
                const bool written = picture == output || (picture == reactive && picture != Resource::none);
                arguments.push_back(plan.bound(arguments, picture, written ? scheduling_access_written : scheduling_access_read));
            });
            arguments.insert(arguments.end(), stated ? 1UZ : 0UZ, storage(1U, objects));
            plan.add({.function = "reconstruction_frame_motion", .grid = {request.width, request.height, 1U}, .cut = scheduling_axis_flags_all},
                std::move(arguments),
                {.records = {Record{history.view}}, .constants = {constant(reconstruction_frame_motion_constant_objects, stated)}});
            return Moved{.picture = output};
        };
        const bool compares = !parts && albedos.diffuse != Resource::none && albedos.specular != Resource::none;
        const bool still = rests(history.view) && changes == Resource::none && !plan.holds(reconstruction_history_role_motion);
        const auto reactive = plan.wants(reconstruction_history_role_reactive) ? plan.result(reconstruction_history_role_reactive, image(scheduling_format_r16_float)) : Resource::none;
        const auto found = moved(compares ? mirror : Mirror{}, albedos, plan.result(reconstruction_history_role_motion, between), reactive);
        const auto motion = plan.holds(reconstruction_history_role_motion) ? Moved{.picture = supplied(reconstruction_history_role_motion), .field = history.motion} : still ? Moved{} : found;

        // --- [GATHERING]

        const auto accumulation = weighed(history.accumulation, history.accumulation.half_life, history.frames);
        const auto gathered = [&](const reconstruction_accumulation& settings, const Drawn& drawn, const Kept& mean, const Kept& state, Resource outline) {
            auto stated = history;
            stated.accumulation = settings;
            stated.motion = drawn.motion.field;
            plan.update({.function = "history_accumulate", .grid = {request.width, request.height, 1U}, .cut = scheduling_axis_flags_all},
                std::array{mean.next, state.next, outline},
                {.resources = {drawn.light, drawn.motion.picture, depth, normal, mean.previous, state.previous, surface.previous, drawn.albedos.diffuse, drawn.albedos.specular, drawn.reflected},
                    .records = {Record{stated}}},
                scheduling_access_written);
            return Gathered{.light = mean.next, .state = state.next};
        };

        // --- [FILTERING]

        const auto smoothed = [&](const Gathered& first, const scheduling_resource& finished) {
            return std::ranges::fold_left(std::views::indices(rounds), first, [&](const Gathered& held, std::uint32_t round) {
                const bool last = round + 1U == rounds;
                const auto made = plan.run({.function = "history_filter"},
                    std::array{last ? finished : between, last ? scheduling_resource{} : between},
                    {.resources = {held.light, held.state, surface.next}, .records = {Record{history}, Record{1U << round}}});
                return Gathered{.light = made.front(), .state = made.back()};
            }).light;
        };
        const auto cleaned = [&](const Drawn& drawn, std::array<reconstruction_history_role, 2> pairs, Resource outline, const scheduling_resource& finished) {
            return smoothed(gathered(accumulation, drawn, kept(pairs[0], pairs[0]), kept(pairs[1], pairs[1]), outline), finished);
        };

        // --- [PICTURE]

        const auto averages = history.antialiasing > 0.0F ? std::optional{weighed(accumulation, history.antialiasing, history.frames)} : std::nullopt;
        const bool composes = parts || albedos.diffuse != Resource::none || albedos.specular != Resource::none || (rounds == 0U && !averages);
        const auto finished = as_role(reconstruction_history_role_picture, image(scheduling_format_any));
        const auto shown = averages ? between : finished;
        const auto divided = parts ? Albedos{.diffuse = albedos.diffuse} : albedos;
        const auto composed = [&](const scheduling_resource& output, Resource cleared, const Albedos& multiplied, Resource images, Resource mirroring) {
            return plan.run({.function = "history_compose"}, output, {.resources = {cleared, multiplied.diffuse, multiplied.specular, images, mirroring}});
        };
        const auto mirrored = [&] {
            const bool seen = history.view.current.camera.lens.width != 0U;
            const Drawn drawn{.light = reflected, .motion = !seen ? motion : still ? Moved{} : moved(mirror, {}, plan.scratch(between), Resource::none), .albedos = {.specular = albedos.specular}};
            return cleaned(drawn, {reconstruction_history_role_reflected_mean, reconstruction_history_role_reflected_state}, Resource::none, between);
        };
        const auto lit = cleaned({.light = light, .motion = motion, .albedos = divided, .reflected = reflected},
            {reconstruction_history_role_mean, reconstruction_history_role_state},
            surface.next,
            composes ? between : shown);
        const auto images = parts ? mirrored() : Resource::none;
        const auto drawn = composes ? composed(shown, lit, divided, images, parts ? albedos.specular : Resource::none) : lit;
        std::ranges::for_each(averages, [&](reconstruction_accumulation settings) {
            settings.certainty = std::numeric_limits<float>::infinity();
            settings.clip = std::min(settings.clip, reconstruction_frame_history_live.accumulation.clip);
            const auto mean = gathered(settings,
                {.light = drawn, .motion = motion},
                kept(reconstruction_history_role_antialiased, reconstruction_history_role_antialiased),
                kept(reconstruction_history_role_antialiased_state, reconstruction_history_role_antialiased_state),
                Resource::none);
            plan.output({.function = "history_compose"}, finished, {.resources = {mean.light, Resource::none, Resource::none, Resource::none, Resource::none}});
        });
        return plan;
    });
}

auto refined(reconstruction_refinement refinement, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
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
            {.resources = {moving, light, gathered.previous}, .records = {Record{refinement}}},
            scheduling_access_written);
        return plan;
    });
}

}

extern "C" auto reconstruction_history_plan(const reconstruction_frame_history* history, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return scheduling::stated([&] { return planned(*history, *request); }, storage, size, refusal);
}

extern "C" auto reconstruction_refinement_plan(const reconstruction_refinement* refinement, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return scheduling::stated([&] { return refined(*refinement, *request); }, storage, size, refusal);
}

}
