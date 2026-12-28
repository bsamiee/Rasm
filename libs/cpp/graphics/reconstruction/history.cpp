#include "history.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <numbers>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/camera.h"
#include "graphics/shading/motion.h"
#include "motion.h"

namespace graphics::reconstruction {

namespace {

using scheduling::any_size;
using scheduling::as_role;
using scheduling::buffer;
using scheduling::Kept;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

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
    motion_field field{frame_motion_field};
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

auto reaching_rounds(const Frame_history& history, const scheduling_request& request) -> std::uint32_t {
    return std::min(history.rounds, static_cast<std::uint32_t>(std::bit_width(std::max({request.width, request.height, 1U}) - 1U)));
}

auto carried(const Frame_history& history, std::uint32_t rounds) -> std::expected<void, scheduling_refusal> {
    constexpr auto endless = std::numeric_limits<double>::infinity();
    const auto least = rounds == 0U ? 0.0 : double{std::numeric_limits<float>::min()};
    return within("frames", double{history.frames}, 1.0, endless).and_then([&] { return within("settled", double{history.settled}, least, std::numeric_limits<double>::max()); }).and_then([&] {
        return within("antialiasing", double{history.antialiasing}, 0.0, endless);
    });
}

auto rests(const Frame_motion& view) -> bool {
    const auto bytes = [](const metal_camera_parameters& camera) static { return std::as_bytes(std::span{&camera, 1UZ}); };
    return view.objects == 0U && std::ranges::equal(bytes(view.current.camera), bytes(view.previous));
}

auto weighed(metal_accumulation settings, float half_life, float frames) -> metal_accumulation {
    const auto longest = settings.interval > 0.0F ? settings.interval * std::numbers::ln2_v<float> * frames : half_life;
    settings.half_life = std::min({settings.half_life, half_life, longest});
    return settings;
}

auto planned(const Frame_history& history, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto rounds = reaching_rounds(history, request);
    return carried(history, rounds).transform([&] {
        Plan plan{request, history_role_picture};
        const auto image = [&](scheduling_format format, std::uint32_t role = 0U) {
            auto content = plane(format, request.width, request.height);
            content.role = role;
            return content;
        };
        const auto supplied = [&](history_role role) { return plan.supplied(role, image(scheduling_format_any)); };
        const auto kept = [&](history_role pair, history_role role) {
            const auto stored = history.frames > 64.0F ? scheduling_format_rgba32_float : scheduling_format_rgba16_float;
            return plan.kept(pair, image(stored, role), any_size(image(scheduling_format_any, role)));
        };
        const auto outlines = image(scheduling_format_rg32_uint, history_role_surface);
        const auto surface = plan.kept(history_role_surface, outlines, any_size(outlines));
        const auto depth = supplied(history_role_depth);
        const auto normal = supplied(history_role_normal);
        const auto reflected = supplied(history_role_reflected);
        const Albedos albedos{.diffuse = supplied(history_role_diffuse_albedo), .specular = supplied(history_role_specular_albedo)};
        const auto identifiers = supplied(history_role_identifiers);
        const auto objects = plan.supplied(history_role_objects, buffer(sizeof(Object_motion) * std::uint64_t{history.view.objects}));
        const auto changes = supplied(history_role_changes);
        const Mirror mirror{.roughness = supplied(history_role_roughness), .reflections = supplied(history_role_reflections)};
        const bool parts = reflected != Resource::none;
        const auto between = image(scheduling_format_rgba16_float);

        // --- [MOTION]

        const auto moved = [&](const Mirror& seen, const Albedos& compared) {
            const auto output = plan.scratch(between);
            const bool stated = objects != Resource::none && identifiers != Resource::none;
            const std::array reads{depth, identifiers, Resource::none, normal, seen.roughness, seen.reflections, changes, compared.diffuse, compared.specular};
            std::vector arguments{plan.bound({}, output, scheduling_access_written)};
            std::ranges::for_each(reads, [&](Resource read) { arguments.push_back(plan.bound(arguments, read, scheduling_access_read)); });
            arguments.insert(arguments.end(), stated ? 1UZ : 0UZ, {.kind = scheduling_argument_kind_buffer, .slot = 1U, .resource = std::to_underlying(objects), .access = scheduling_access_read});
            const std::array constants{scheduling_constant{.index = frame_motion_constant_objects, .value = stated ? 1U : 0U, .type = scheduling_constant_type_bool}};
            plan.add({.function = "frame_motion", .constants = constants.data(), .constant_count = constants.size(), .grid = {request.width, request.height, 1U}, .cut = scheduling_axis_flags_all},
                std::move(arguments),
                {.records = {Record{history.view}}});
            return Moved{.picture = output};
        };
        const bool compares = !parts && albedos.diffuse != Resource::none && albedos.specular != Resource::none;
        const bool still = rests(history.view) && changes == Resource::none && !plan.holds(history_role_motion);
        const auto motion = plan.holds(history_role_motion) ? Moved{.picture = supplied(history_role_motion), .field = history.motion} : still ? Moved{} : moved(compares ? mirror : Mirror{}, albedos);

        // --- [GATHERING]

        const auto accumulation = weighed(history.accumulation, history.accumulation.half_life, history.frames);
        const auto gathered = [&](const metal_accumulation& settings, const Drawn& drawn, const Kept& mean, const Kept& state, Resource outline) {
            const History_parameters parameters{.accumulation = settings, .depth = history.view.current.depth, .motion = drawn.motion.field};
            plan.update({.function = "history_accumulate", .grid = {request.width, request.height, 1U}, .cut = scheduling_axis_flags_all},
                std::array{mean.next, state.next, outline},
                {.resources = {drawn.light, drawn.motion.picture, depth, normal, mean.previous, state.previous, surface.previous, drawn.albedos.diffuse, drawn.albedos.specular, drawn.reflected},
                    .records = {Record{parameters}}},
                scheduling_access_written);
            return Gathered{.light = mean.next, .state = state.next};
        };

        // --- [FILTERING]

        const auto smoothed = [&](const Gathered& first, const scheduling_resource& finished) {
            return std::ranges::fold_left(std::views::indices(rounds), first, [&](const Gathered& held, std::uint32_t round) {
                const bool last = round + 1U == rounds;
                const History_filter filter{.accumulation = accumulation, .settled = history.settled, .stride = 1U << round};
                const auto made = plan.run({.function = "history_filter"},
                    std::array{last ? finished : between, last ? scheduling_resource{} : between},
                    {.resources = {held.light, held.state, surface.next}, .records = {Record{filter}}});
                return Gathered{.light = made.front(), .state = made.back()};
            }).light;
        };
        const auto cleaned = [&](const Drawn& drawn, std::array<history_role, 2> pairs, Resource outline, const scheduling_resource& finished) {
            return smoothed(gathered(accumulation, drawn, kept(pairs[0], pairs[0]), kept(pairs[1], pairs[1]), outline), finished);
        };

        // --- [PICTURE]

        const bool averages = history.antialiasing > 0.0F;
        const bool composes = rounds == 0U || parts || albedos.diffuse != Resource::none || albedos.specular != Resource::none;
        const auto finished = averages ? between : as_role(history_role_picture, image(scheduling_format_any));
        const auto divided = parts ? Albedos{.diffuse = albedos.diffuse} : albedos;
        const auto mirrored = [&] {
            const Drawn drawn{.light = reflected, .motion = still ? Moved{} : moved(mirror, {}), .albedos = {.specular = albedos.specular}};
            return cleaned(drawn, {history_role_reflected_mean, history_role_reflected_state}, Resource::none, between);
        };
        const auto light = cleaned({.light = supplied(history_role_light), .motion = motion, .albedos = divided, .reflected = reflected},
            {history_role_mean, history_role_state},
            surface.next,
            composes ? between : finished);
        const auto composed = [&] {
            const auto image_light = parts ? mirrored() : Resource::none;
            const auto mirroring = parts ? albedos.specular : Resource::none;
            return plan.run({.function = "history_compose"}, finished, {.resources = {light, divided.diffuse, divided.specular, image_light, mirroring}});
        };
        const auto drawn = composes ? composed() : light;
        const auto averaged = [&] {
            return gathered(weighed(accumulation, history.antialiasing, history.frames),
                {.light = drawn, .motion = motion},
                kept(history_role_antialiased, history_role_picture),
                kept(history_role_antialiased_state, history_role_antialiased_state),
                Resource::none);
        };
        static_cast<void>(averages ? averaged() : Gathered{});
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto reconstruction_history_plan(const Frame_history* history, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::reconstruction::planned(*history, *request); }, storage, size, refusal);
}
