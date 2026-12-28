#include "sensors.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/kernel.h"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::every;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reach;
using scheduling::Record;
using scheduling::Resource;
using scheduling::standing_whole;
using scheduling::texels;
using scheduling::within;
using scheduling::within_limits;

// --- [TYPES] ---------------------------------------------------------------------------

struct Side {
    std::uint32_t first;
    std::uint32_t count;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto rows_of(const imaging_sensor_capture& capture, std::uint32_t height) -> double {
    const auto held = std::max(std::round(1.0e+6 * double{capture.height} / double{capture.sensor.pitch}), 1.0);
    return capture.rows > 0U ? static_cast<double>(capture.rows) : std::min(held, static_cast<double>(height));
}

auto carried(const imaging_sensor_capture& capture) -> std::expected<void, scheduling_refusal> {
    return within_limits(capture, capture.height, capture.sensor.pitch, capture.sensor.well, capture.sensor.speed, capture.exposure.sensitivity, capture.rows, capture.sensor.efficiency);
}

auto sensels_under(std::uint32_t origin, std::uint32_t pixels, std::uint32_t whole, std::uint32_t sensels) -> Side {
    const auto first = std::uint64_t{origin} * sensels / whole;
    const auto end = ((std::uint64_t{origin} + pixels) * sensels + whole - 1U) / whole;
    return {.first = static_cast<std::uint32_t>(first), .count = static_cast<std::uint32_t>(end - first)};
}

auto planned(const imaging_sensor_capture& stated, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr std::uint16_t neighbors = 2U;
    const auto whole = stated.whole.x > 0U && stated.whole.y > 0U ? stated.whole : metal_grid_origin{.x = request.width, .y = request.height};
    const auto sensels = [&](std::uint32_t pixels) { return static_cast<std::uint32_t>(std::round(rows_of(stated, whole.y) * pixels / whole.y)); };
    return carried(stated)
        .and_then([&] {
            return every(within("rows", sensels(whole.x), 1.0, grid_longest_side),
                within("origin.x", stated.origin.x, 0.0, static_cast<double>(whole.x) - request.width),
                within("origin.y", stated.origin.y, 0.0, static_cast<double>(whole.y) - request.height));
        })
        .transform([&] {
            Plan plan{request, imaging_sensor_role_picture};
            auto capture = stated;
            capture.rows = sensels(whole.y);
            capture.whole = {.x = sensels(whole.x), .y = capture.rows};
            const auto across = sensels_under(stated.origin.x, request.width, whole.x, capture.whole.x);
            const auto down = sensels_under(stated.origin.y, request.height, whole.y, capture.whole.y);
            capture.origin = {.x = across.first, .y = down.first};
            const std::vector records{Record{capture}, Record{stated.origin, whole}};
            const bool joined = capture.whole.x != whole.x || capture.whole.y != whole.y;
            const auto pixels = std::max(static_cast<float>(whole.x) / static_cast<float>(capture.whole.x), static_cast<float>(whole.y) / static_cast<float>(capture.whole.y));
            const auto around = [&](std::uint16_t cells) { return Reach{.across = texels(cells * pixels), .down = texels(cells * pixels)}; };
            const auto beside = joined ? around(1U) : Reach{};
            const auto layered = capture.sensor.filter == imaging_sensor_filter_layered;
            const auto picture = as_role(imaging_sensor_role_picture, plan.picture(scheduling_format_any));
            const auto scene = plan.supplied(imaging_sensor_role_scene);
            const auto meant = [&] {
                const auto columns = standing_whole(plane(scheduling_format_rgba32_float, request.width, 1U));
                return plan.run({.function = "imaging_area_mean", .weight = static_cast<float>(request.height)}, as_role(imaging_sensor_role_columns, columns), {.resources = {scene}});
            };
            const bool smears = capture.sensor.smear > 0.0F || plan.wants(imaging_sensor_role_columns);
            const auto smear = plan.holds(imaging_sensor_role_columns) ? plan.supplied(imaging_sensor_role_columns, standing_whole(plane(scheduling_format_any, 0U, 0U)))
                               : smears                                ? meant()
                                                                       : Resource::none;
            const auto raw = plan.run({.function = "imaging_sensor_expose"},
                as_role(imaging_sensor_role_raw, plane(layered ? scheduling_format_rgba32_float : scheduling_format_r32_float, across.count, down.count)),
                {.resources = {scene, plan.supplied(imaging_sensor_role_infrared), plan.supplied(imaging_sensor_role_lamp), smear}, .records = records, .reach = {beside, beside, beside, Reach{}}});
            const auto develop = [&](const scheduling_resource& output) {
                return plan.run({.function = "imaging_sensor_develop"}, output, {.resources = {raw, scene}, .records = records, .reach = {around(neighbors), beside}});
            };
            const auto developed = [&] { return develop(as_role(imaging_sensor_role_developed, plane(scheduling_format_rgba16_float, across.count, down.count))); };
            joined ? plan.run({.function = "imaging_sensor_resolve"}, picture, {.resources = {developed()}, .records = records, .reach = {beside}}) : develop(picture);
            return plan;
        });
}

}

extern "C" auto imaging_sensor_plan(const imaging_sensor_capture* capture, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*capture, *request); }, storage, size, refusal);
}

}
