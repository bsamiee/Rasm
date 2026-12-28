#include "defocus.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <ranges>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "lens.h"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::halved;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr float hidden_weight = 0x1p-8F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Blurred {
    scheduling_resource image;
    Resource light;
    Resource radius;
};

struct Light {
    Resource light{};
    Resource share{};
};

struct Gathered {
    Light own;
    Light behind;
};

struct Scene {
    const Defocus& defocus;
    Defocus_level level;
    Blurred finest;
    Resource glass;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [EXTENT]

auto widest_reach(const Defocus& defocus) -> float {
    const auto& scale = defocus.channel_scale;
    return lens_reach(defocus.lens.pupil) * std::max({scale.x, scale.y, scale.z, scale.w});
}

auto even(const Plan& plan) -> bool { return !plan.holds(defocus_role_radius) && !plan.holds(defocus_role_depth); }

auto finest_level(const Defocus& defocus, const Plan& plan, const scheduling_request& request) -> Defocus_level {
    const auto height = static_cast<float>(request.height);
    const auto spread = widest_reach(defocus);
    const auto stated = height * (even(plan) ? std::min(std::abs(defocus.radius), defocus.limit) : defocus.limit);
    const auto halvings = std::log2(static_cast<float>(std::min(request.width, request.height)));
    const auto last = std::clamp(std::ceil(std::log2(stated * spread / defocus.detail)), 0.0F, std::floor(halvings));
    const bool hides = !even(plan) && defocus.strength.x > 0.0F && !plan.holds(defocus_role_behind);
    return {
        .texels = 1.0F,
        .limit = std::min(stated, std::exp2(last) * defocus.detail / spread),
        .side = 1.0F,
        .hidden = hides ? hidden_weight : 0.0F,
        .level = 0.0F,
        .last = last,
        .layered = plan.holds(defocus_role_behind) ? 1U : 0U,
        .reserved = 0U
    };
}

auto at_level(const Scene& scene, const scheduling_resource& image, float level, float side) -> Defocus_level {
    auto held = scene.level;
    held.texels = static_cast<float>(image.extent[1]) / static_cast<float>(scene.finest.image.extent[1]);
    held.level = level;
    held.side = side;
    held.hidden = side < 0.0F ? 0.0F : held.hidden;
    return held;
}

auto gathers(const Scene& scene, float level, bool is_even) -> bool {
    const auto reach = std::abs(scene.defocus.radius) * static_cast<float>(scene.finest.image.extent[1]) * widest_reach(scene.defocus);
    return !is_even || defocus_passed(defocus_octave(reach, scene.defocus.detail, scene.level.last), level, 0.0F) < 1.0F;
}

auto reads(const Scene& scene) -> float {
    const auto across = 2.0F * scene.defocus.detail + 1.0F;
    return across * across;
}

// --- [SIDES]

auto reduced(Plan& plan, const Scene& scene, float side) -> std::vector<Blurred> {
    return std::ranges::fold_left(std::views::indices(static_cast<std::uint32_t>(scene.level.last)), std::vector{scene.finest}, [&](std::vector<Blurred> levels, std::uint32_t level) {
        const auto finer = levels.back();
        auto image = halved(finer.image);
        auto blur = image;
        blur.format = scheduling_format_rg16_float;
        const auto made = plan.run({.function = "imaging_defocus_reduce"},
            std::array{image, blur},
            {.resources = {finer.light, finer.radius}, .records = {Record{scene.defocus}, Record{at_level(scene, finer.image, static_cast<float>(level), side)}}});
        levels.push_back({.image = image, .light = made[0], .radius = made[1]});
        return levels;
    });
}

auto gathered(Plan& plan, const Scene& scene, float side, bool is_even) -> Gathered {
    const auto levels = reduced(plan, scene, side);
    const auto resolves = [&](std::size_t level) { return gathers(scene, static_cast<float>(level), is_even); };
    return std::ranges::fold_left(
        std::views::indices(levels.size()) | std::views::drop(1U) | std::views::reverse | std::views::filter(resolves), Gathered{}, [&](const Gathered& held, std::size_t index) {
            const auto& level = levels[index];
            const auto none = scheduling_resource{};
            const auto behind = side < 0.0F ? none : level.image;
            const auto made = plan.run({.function = "imaging_defocus_gather", .weight = reads(scene)},
                std::array{level.image, level.image, behind, behind},
                {.resources = {level.light, level.radius, held.own.light, held.own.share, held.behind.light, held.behind.share, scene.glass},
                    .records = {Record{scene.defocus}, Record{at_level(scene, level.image, static_cast<float>(index), side)}}});
            return Gathered{.own = {.light = made[0], .share = made[1]}, .behind = {.light = made[2], .share = made[3]}};
        });
}

// --- [OPENING]

auto passes_all(const Lens_glass& glass) -> bool { return glass.ring_depth == 0.0F && glass.density == 0.0F && glass.closing >= 1.0F && glass.dust == 0.0F; }

auto prepared_opening(Plan& plan, const Defocus& defocus, Resource picture) -> Resource {
    const auto content = plane(scheduling_format_rgba16_float, lens_opening_side, lens_opening_side);
    const auto pass = scheduling_pass{
        .function = "imaging_lens_opening",
        .grid = {1U, 1U, 1U},
        .unit = scheduling_unit_groups,
        .group = {lens_opening_group, lens_opening_group, 1U},
    };
    const auto drawn = [&](Plan& made, Resource shape) {
        const auto opening = made.result(defocus_role_opening, content);
        made.update(pass, opening, {.resources = {shape}, .records = {Record{defocus.lens.pupil}, Record{defocus.glass}}}, scheduling_access_written);
        return opening;
    };
    return picture != Resource::none   ? drawn(plan, picture)
           : passes_all(defocus.glass) ? plan.supplied(defocus_role_opening, content)
                                       : plan.prepared(defocus_role_opening, content, [&](Plan& made) { return drawn(made, Resource::none); });
}

// --- [REFUSALS]

auto accepted(const Defocus& defocus, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    constexpr double least = std::numeric_limits<float>::min();
    constexpr double most = std::numeric_limits<float>::max();
    constexpr double longest = std::numeric_limits<std::uint16_t>::max();
    const auto& focus = defocus.lens.focus;
    const Plan plan{request, defocus_role_picture};
    const bool measured = plan.holds(defocus_role_depth) && !plan.holds(defocus_role_radius);
    return within("width", request.width, 1.0, longest)
        .and_then([&] { return within("height", request.height, 1.0, longest); })
        .and_then([&] { return within("scene", plan.holds(defocus_role_scene) ? 1.0 : 0.0, plan.wants(defocus_role_picture) ? 1.0 : 0.0, 1.0); })
        .and_then([&] { return within("detail", defocus.detail, 4.0, defocus_reach_limit); })
        .and_then([&] { return within("limit", defocus.limit, 0.0, 1.0); })
        .and_then([&] { return within("lens.pupil", widest_reach(defocus), least, most); })
        .and_then([&] { return measured ? within("lens.focus.distance", focus.distance, std::nextafter(double{focus.focal_length}, most), most) : std::expected<void, scheduling_refusal>{}; })
        .and_then([&] { return measured ? within("lens.focus", lens_spread(focus), least, most) : std::expected<void, scheduling_refusal>{}; });
}

// --- [PICTURE]

auto defocused(const Defocus& defocus, const scheduling_request& request) -> Plan {
    Plan plan{request, defocus_role_picture};
    const auto image = plane(scheduling_format_rgba16_float, request.width, request.height);
    const auto supplied = [&](defocus_role role) { return plan.supplied(role, plane(scheduling_format_any, request.width, request.height)); };
    const auto measured = [&] {
        return plan.run({.function = "imaging_defocus_radius"},
            as_role(defocus_role_radius, plane(scheduling_format_r16_float, request.width, request.height)),
            {.resources = {supplied(defocus_role_depth), supplied(defocus_role_strength)}, .records = {Record{defocus}}});
    };
    const auto light = supplied(defocus_role_scene);
    const auto radius = plan.holds(defocus_role_depth) || plan.holds(defocus_role_radius) ? measured() : Resource::none;
    const Scene scene{
        .defocus = defocus,
        .level = finest_level(defocus, plan, request),
        .finest = {.image = image, .light = light, .radius = radius},
        .glass = prepared_opening(plan, defocus, plan.supplied(defocus_role_aperture, plane(scheduling_format_any, 0U, 0U)))
    };
    const bool is_even = even(plan);
    const bool fronts = is_even ? defocus.radius < 0.0F : defocus.strength.x > 0.0F;
    const bool backs = !is_even || defocus.radius >= 0.0F;
    const auto front = fronts ? gathered(plan, scene, -1.0F, is_even).own : Light{};
    const auto back = backs ? gathered(plan, scene, 1.0F, is_even) : Gathered{};
    plan.update({.function = "imaging_defocus_resolve", .grid = {request.width, request.height, 1U}, .cut = scheduling_axis_flags_all, .weight = reads(scene)},
        plan.result(defocus_role_picture, plane(scheduling_format_any, request.width, request.height)),
        {.resources =
                {light,
                    radius,
                    front.light,
                    front.share,
                    back.own.light,
                    back.own.share,
                    back.behind.light,
                    back.behind.share,
                    scene.glass,
                    supplied(defocus_role_behind),
                    supplied(defocus_role_grain)},
            .records = {Record{defocus}, Record{scene.level}}},
        scheduling_access_written);
    return plan;
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_defocus_plan(const Defocus* defocus, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) -> std::size_t {
    return graphics::scheduling::stated(
        [&] { return graphics::imaging::accepted(*defocus, *request).transform([&] { return graphics::imaging::defocused(*defocus, *request); }); }, storage, size, refusal);
}
