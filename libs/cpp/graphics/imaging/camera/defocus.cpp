#include "defocus.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <ranges>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/fields/chain.h"
#include "lens.h"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::halved;
using scheduling::Handle;
using scheduling::listed;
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

struct Sides {
    bool even;
    bool front;
    bool back;
    float widest;
};

struct Scene {
    const imaging_defocus& defocus;
    imaging_defocus_level level;
    Blurred finest;
    Resource glass;
    Sides sides;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [EXTENT]

auto widest_reach(const imaging_defocus& defocus) -> float {
    const auto& scale = defocus.channel_scale;
    return lens_reach(defocus.lens.pupil) * std::max({scale.x, scale.y, scale.z, scale.w});
}

auto sides_of(const imaging_defocus_shot& shot, const Plan& plan) -> Sides {
    const auto& defocus = shot.defocus;
    const bool alone = shot.fields == nullptr && !plan.holds(imaging_defocus_role_radius) && !plan.holds(imaging_defocus_role_depth);
    const bool even = alone && !plan.holds(imaging_defocus_role_share);
    return {
        .even = even,
        .front = alone ? defocus.radius < 0.0F : shot.fields != nullptr || plan.holds(imaging_defocus_role_radius) || defocus.strength.x > 0.0F,
        .back = !even || defocus.radius >= 0.0F,
        .widest = alone ? std::min(std::abs(defocus.radius), defocus.limit) : defocus.limit
    };
}

auto finest_level(const imaging_defocus& defocus, const Sides& sides, const Plan& plan, const scheduling_request& request) -> imaging_defocus_level {
    const auto height = static_cast<float>(request.height);
    const auto spread = widest_reach(defocus);
    const auto stated = height * sides.widest;
    const auto halvings = std::log2(static_cast<float>(std::min(request.width, request.height)));
    const auto last = std::clamp(std::ceil(std::log2(stated * spread / defocus.detail)), 0.0F, std::floor(halvings));
    const bool hides = !sides.even && sides.front && !plan.holds(imaging_defocus_role_behind);
    return {
        .texels = 1.0F,
        .limit = std::min(stated, std::exp2(last) * defocus.detail / spread),
        .side = 1.0F,
        .hidden = hides ? hidden_weight : 0.0F,
        .level = 0.0F,
        .last = last,
        .layered = plan.holds(imaging_defocus_role_behind) ? 1U : 0U,
        .reserved = 0U
    };
}

auto at_level(const Scene& scene, const scheduling_resource& image, float level, float side) -> imaging_defocus_level {
    auto held = scene.level;
    held.texels = static_cast<float>(image.extent[1]) / static_cast<float>(scene.finest.image.extent[1]);
    held.level = level;
    held.side = side;
    held.hidden = side < 0.0F ? 0.0F : held.hidden;
    return held;
}

auto gathers(const Scene& scene, float level) -> bool {
    const auto reach = std::abs(scene.defocus.radius) * static_cast<float>(scene.finest.image.extent[1]) * widest_reach(scene.defocus);
    return !scene.sides.even || imaging_defocus_passed(imaging_defocus_octave(reach, scene.defocus.detail, scene.level.last), level, 0.0F) < 1.0F;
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

auto gathered(Plan& plan, const Scene& scene, float side) -> Gathered {
    const auto levels = reduced(plan, scene, side);
    const auto resolves = [&](std::size_t level) { return gathers(scene, static_cast<float>(level)); };
    return std::ranges::fold_left(
        std::views::indices(levels.size()) | std::views::drop(1U) | std::views::reverse | std::views::filter(resolves), Gathered{}, [&](const Gathered& held, std::size_t index) {
            const auto& level = levels[index];
            const auto none = scheduling_resource{};
            const auto behind = side < 0.0F ? none : level.image;
            const auto made = plan.run({.function = "imaging_defocus_gathered", .weight = reads(scene)},
                std::array{level.image, level.image, behind, behind},
                {.resources = {level.light, level.radius, held.own.light, held.own.share, held.behind.light, held.behind.share, scene.glass},
                    .records = {Record{scene.defocus}, Record{at_level(scene, level.image, static_cast<float>(index), side)}}});
            return Gathered{.own = {.light = made[0], .share = made[1]}, .behind = {.light = made[2], .share = made[3]}};
        });
}

// --- [OPENING]

auto prepared_opening(Plan& plan, const Lens_pupil& pupil, const Lens_glass& glass) -> Resource {
    const auto content = plane(scheduling_format_rgba16_float, lens_opening_side, lens_opening_side);
    const auto picture = plan.supplied(imaging_defocus_role_aperture, plane(scheduling_format_any, 0U, 0U));
    const auto pass = scheduling_pass{
        .function = "imaging_lens_opening",
        .grid = {1U, 1U, 1U},
        .unit = scheduling_unit_groups,
        .group = {lens_opening_group, lens_opening_group, 1U},
    };
    const auto drawn = [&](Plan& made, Resource shape) {
        const auto opening = made.result(imaging_defocus_role_opening, content);
        made.update(pass, opening, {.resources = {shape}, .records = {Record{pupil}, Record{glass}}}, scheduling_access_written);
        return opening;
    };
    return picture != Resource::none ? drawn(plan, picture)
           : lens_glass_clear(glass) ? plan.supplied(imaging_defocus_role_opening, content)
                                     : plan.prepared(imaging_defocus_role_opening, content, [&](Plan& made) { return drawn(made, Resource::none); });
}

// --- [RADIUS]

auto chain_length(const imaging_defocus_shot& shot, std::uint32_t field_chain_header::* length) -> std::uint32_t {
    return std::ranges::fold_left(listed(static_cast<const field_chain_header*>(shot.fields), 1UZ) | std::views::transform(length), 0U, std::plus{});
}

auto measured_radius(Plan& plan, const imaging_defocus_shot& shot, const scheduling_request& request) -> Resource {
    const auto any = plane(scheduling_format_any, request.width, request.height);
    const auto made = plane(scheduling_format_r16_float, request.width, request.height);
    const auto depth = plan.supplied(imaging_defocus_role_depth, any);
    const auto radius = plan.supplied(imaging_defocus_role_radius, any);
    const auto share = plan.supplied(imaging_defocus_role_share, plane(scheduling_format_any, 0U, 0U));
    const auto pictures = chain_length(shot, &field_chain_header::pictures);
    const auto handle = [&](std::uint32_t index) {
        return Handle{.record = 2U, .offset = sizeof(std::uint64_t) * index, .texture = plan.supplied(imaging_defocus_role_followed + index, plane(scheduling_format_any, 0U, 0U))};
    };
    const auto measured = [&] {
        return plan.run({.function = "imaging_defocus_radii"},
            radius == Resource::none ? as_role(imaging_defocus_role_radius, made) : made,
            {.resources = {depth, radius, share},
                .records =
                    {Record{shot.defocus}, Record{listed(static_cast<const std::byte*>(shot.fields), chain_length(shot, &field_chain_header::bytes))}, Record{std::vector<std::uint64_t>(pictures)}},
                .handles = std::views::indices(pictures) | std::views::transform(handle) | std::ranges::to<std::vector>()});
    };
    return radius != Resource::none && share == Resource::none ? radius : measured();
}

// --- [REFUSALS]

auto accepted(const imaging_defocus_shot& shot, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    constexpr double least = std::numeric_limits<float>::min();
    constexpr double most = std::numeric_limits<float>::max();
    constexpr double longest = std::numeric_limits<std::uint16_t>::max();
    constexpr double most_pictures = std::numeric_limits<std::uint64_t>::digits - imaging_defocus_role_followed;
    const auto& defocus = shot.defocus;
    const auto& focus = defocus.lens.focus;
    const Plan plan{request, imaging_defocus_role_picture};
    const bool measured = plan.holds(imaging_defocus_role_depth) && !plan.holds(imaging_defocus_role_radius);
    return within("width", request.width, 1.0, longest)
        .and_then([&] { return within("height", request.height, 1.0, longest); })
        .and_then([&] { return within("scene", plan.holds(imaging_defocus_role_scene) ? 1.0 : 0.0, plan.wants(imaging_defocus_role_picture) ? 1.0 : 0.0, 1.0); })
        .and_then([&] { return within("fields", chain_length(shot, &field_chain_header::pictures), 0.0, most_pictures); })
        .and_then([&] { return within("defocus.detail", defocus.detail, 4.0, defocus_reach_limit); })
        .and_then([&] { return within("defocus.limit", defocus.limit, 0.0, 1.0); })
        .and_then([&] { return within("defocus.lens.pupil", widest_reach(defocus), least, most); })
        .and_then([&] { return measured ? within("defocus.lens.focus.distance", focus.distance, std::nextafter(double{focus.focal_length}, most), most) : std::expected<void, scheduling_refusal>{}; })
        .and_then([&] { return measured ? within("defocus.lens.focus", lens_spread(focus), least, most) : std::expected<void, scheduling_refusal>{}; });
}

// --- [PICTURE]

auto defocused(const imaging_defocus_shot& shot, const scheduling_request& request) -> Plan {
    Plan plan{request, imaging_defocus_role_picture};
    const auto& defocus = shot.defocus;
    const auto supplied = [&](imaging_defocus_role role) { return plan.supplied(role, plane(scheduling_format_any, request.width, request.height)); };
    const auto sides = sides_of(shot, plan);
    const auto light = supplied(imaging_defocus_role_scene);
    const auto radius = sides.even ? Resource::none : measured_radius(plan, shot, request);
    const Scene scene{
        .defocus = defocus,
        .level = finest_level(defocus, sides, plan, request),
        .finest = {.image = plane(scheduling_format_rgba16_float, request.width, request.height), .light = light, .radius = radius},
        .glass = prepared_opening(plan, defocus.lens.pupil, defocus.glass),
        .sides = sides
    };
    const auto front = sides.front ? gathered(plan, scene, -1.0F).own : Light{};
    const auto back = sides.back ? gathered(plan, scene, 1.0F) : Gathered{};
    plan.update({.function = "imaging_defocus_resolve", .grid = {request.width, request.height, 1U}, .cut = scheduling_axis_flags_all, .weight = reads(scene)},
        plan.result(imaging_defocus_role_picture, plane(scheduling_format_any, request.width, request.height)),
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
                    supplied(imaging_defocus_role_behind),
                    supplied(imaging_defocus_role_grain)},
            .records = {Record{defocus}, Record{scene.level}}},
        scheduling_access_written);
    return plan;
}

// --- [SHAPES]

auto shaped(const imaging_defocus_shapes& shapes, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return within("columns", shapes.columns, 1.0, request.width).and_then([&] { return within("rows", shapes.rows, 1.0, request.height); }).transform([&] {
        Plan plan{request, imaging_defocus_role_picture};
        plan.run({.function = "imaging_defocus_shapes"},
            as_role(imaging_defocus_role_picture, plane(scheduling_format_any, request.width, request.height)),
            {.resources = {prepared_opening(plan, shapes.pupil, shapes.glass)}, .records = {Record{shapes}}});
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_defocus_plan(const imaging_defocus_shot* shot, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::accepted(*shot, *request).transform([&] { return graphics::imaging::defocused(*shot, *request); }); }, storage, size, refusal);
}

extern "C" auto imaging_defocus_shapes_plan(const imaging_defocus_shapes* shapes, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::shaped(*shapes, *request); }, storage, size, refusal);
}
