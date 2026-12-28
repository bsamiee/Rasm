#include "pose_hold.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "graphics/imaging/filters/downsampling.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/kernel.h"

namespace graphics::imaging {

namespace {

using scheduling::around;
using scheduling::as_role;
using scheduling::every;
using scheduling::forgetting;
using scheduling::Plan;
using scheduling::Reads;
using scheduling::Record;
using scheduling::Resource;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto ground(Plan& plan, Resource picture, Resource timing) -> Resource {
    const auto levels = halvings(plan.picture(scheduling_format_rgba32_float));
    const auto count = static_cast<std::uint32_t>(levels.size());
    const auto first = plan.run({.function = "imaging_pose_ground"}, levels.front(), {.resources = {picture, timing}});
    return spread_levels(
        first,
        count,
        count - 1U,
        [&](std::uint32_t level, Resource finer) { return plan.run({.function = "imaging_spread_reduced"}, levels[level], {.resources = {finer}, .reach = {around(2U)}}); },
        [&](std::uint32_t level, Resource fine, Resource coarse) {
            return plan.run({.function = "imaging_spread_joined"}, levels[level], {.resources = {fine, coarse}, .reach = {around(1U), around(1U)}});
        })
        .front()
        .joined;
}

auto planned(const imaging_pose_hold& hold, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto poses = data::outcomes::borrowed(hold.poses, hold.count);
    return every(scheduling::sized(request),
        scheduling::supplies(request, imaging_pose_role_picture, "picture"),
        scheduling::supplies(request, imaging_pose_role_objects, "objects"),
        scheduling::within_limits(hold, hold.count),
        scheduling::each_row(poses, [](const imaging_pose& pose, std::uint32_t row) static { return scheduling::entry_within_limits<&imaging_pose_hold::poses>(pose, row); }))
        .transform([&] {
            Plan plan{request, imaging_pose_role_shown};
            const auto picture = plan.supplied(imaging_pose_role_picture);
            const auto objects = plan.supplied(imaging_pose_role_objects);
            const auto camera = plan.supplied(imaging_pose_role_camera, scheduling::any_size(plan.picture(scheduling_format_any)));
            const auto plate = plan.supplied(imaging_pose_role_plate);
            const auto last = poses.empty() ? 0U : std::ranges::max(poses | std::views::transform(&imaging_pose::object));
            std::vector<std::uint32_t> table(last + 1U, 1U);
            std::ranges::for_each(std::views::zip(std::views::iota(1U), poses), [&](const auto& numbered) {
                const auto& [order, pose] = numbered;
                table[pose.object] = order * imaging_pose_stride + pose.frames;
            });
            const auto timing = plan.run({.function = "imaging_pose_timing"}, plan.picture(scheduling_format_r32_float), {.resources = {objects}, .records = {Record{table}, Record{last}}});
            const auto stated = std::abs(hold.camera.span) > 0.0F;
            auto field = stated ? hold.camera : shading_motion_field_displacement(-1.0F);
            field.confident = hold.camera.confident;
            const auto seconds = stated && hold.interval > 0.0F ? -hold.interval : -std::abs(field.span);
            const auto active = [&](std::uint32_t frames) { return std::ranges::contains(poses, frames, &imaging_pose::frames); };
            auto durations = std::views::iota(2U, std::uint32_t{imaging_pose_longest} + 1U) | std::views::filter(active);
            std::array<Resource, imaging_pose_layers> light{};
            std::array<Resource, imaging_pose_layers> labels{};
            std::ranges::for_each(durations, [&](std::uint32_t frames) {
                const auto index = frames - 2U;
                const auto age = hold.frame % frames;
                const auto kept = [&](std::uint32_t pair, scheduling_format format) {
                    return plan.kept(pair, as_role(imaging_pose_role_kept + pair, forgetting(plan.picture(format), static_cast<double>(age))));
                };
                const auto color = kept(2U * index, scheduling_format_rgba16_float);
                const auto label = kept(2U * index + 1U, camera == Resource::none ? scheduling_format_r32_float : scheduling_format_rgba32_float);
                plan.update({.function = "imaging_pose_kept", .grid = {request.width, request.height, 1U}, .cut = scheduling_axis_flags_all},
                    std::array{color.next, label.next},
                    {.resources = {picture, timing, camera, age > 0U ? color.previous : Resource::none, age > 0U ? label.previous : Resource::none}, .records = {Record{field}, Record{seconds}}},
                    scheduling_access_written);
                light[index] = color.next;
                labels[index] = label.next;
            });
            const auto fill =
                plate == Resource::none && std::ranges::any_of(durations, [&](std::uint32_t frames) { return hold.frame % frames != 0U; }) ? ground(plan, picture, timing) : Resource::none;
            Reads reads{.resources = {picture, timing, plate, fill}, .records = {Record{hold.frame}}};
            reads.resources.append_range(light);
            reads.resources.append_range(labels);
            plan.output({.function = "imaging_pose_shown"}, as_role(imaging_pose_role_shown, plan.picture(scheduling_format_any)), reads);
            return plan;
        });
}

}

// --- [INTERFACE]

extern "C" auto imaging_pose_hold_plan(const imaging_pose_hold* hold, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*hold, *request); }, storage, size, refusal);
}

}
