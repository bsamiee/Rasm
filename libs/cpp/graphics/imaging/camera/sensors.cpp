#include "sensors.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <utility>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/kernel.h"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto rows_of(const imaging_sensor_capture& capture, std::uint32_t height) -> double {
    const auto held = std::max(std::round(1.0e+6 * double{capture.height} / double{capture.sensor.pitch}), 1.0);
    return capture.rows > 0U ? static_cast<double>(capture.rows) : std::min(held, static_cast<double>(height));
}

auto carried(const imaging_sensor_capture& capture) -> std::expected<void, scheduling_refusal> {
    return every(within("height", capture.height, least_normal, greatest_finite),
        within("sensor.pitch", capture.sensor.pitch, least_normal, greatest_finite),
        within("sensor.well", capture.sensor.well, least_normal, greatest_finite),
        within("sensor.efficiency", capture.sensor.efficiency, least_normal, 1.0),
        within("sensor.speed", capture.sensor.speed, least_normal, greatest_finite),
        within("exposure.sensitivity", capture.exposure.sensitivity, least_normal, greatest_finite),
        within("rows", capture.rows, 0.0, grid_longest_side));
}

auto planned(const imaging_sensor_capture& stated, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto whole = stated.whole.y > 0U ? stated.whole : metal_grid_origin{request.width, request.height};
    const auto sensels = [&](std::uint32_t pixels) { return static_cast<std::uint32_t>(std::round(rows_of(stated, whole.y) * pixels / whole.y)); };
    return carried(stated).and_then([&] { return within("rows", sensels(whole.x), 1.0, grid_longest_side); }).transform([&] {
        Plan plan{request, imaging_sensor_role_picture};
        auto capture = stated;
        capture.rows = sensels(whole.y);
        capture.origin = {sensels(stated.origin.x), sensels(stated.origin.y)};
        capture.whole = {sensels(whole.x), capture.rows};
        const auto width = std::max(sensels(request.width), 1U);
        const auto height = std::max(sensels(request.height), 1U);
        const auto layered = capture.sensor.filter == imaging_sensor_filter_layered;
        const auto picture = as_role(imaging_sensor_role_picture, plan.picture(scheduling_format_any));
        const auto scene = plan.supplied(imaging_sensor_role_scene);
        const auto columns = [&] {
            return plan.run({.function = "imaging_area_mean", .weight = static_cast<float>(request.height)}, plane(scheduling_format_rgba32_float, request.width, 1U), {.resources = {scene}});
        };
        const auto smear = capture.sensor.smear > 0.0F ? columns() : Resource::none;
        const auto raw = plan.run({.function = "imaging_sensor_expose"},
            as_role(imaging_sensor_role_raw, plane(layered ? scheduling_format_rgba32_float : scheduling_format_r32_float, width, height)),
            {.resources = {scene, plan.supplied(imaging_sensor_role_infrared), plan.supplied(imaging_sensor_role_lamp), smear}, .records = {Record{capture}}});
        const auto develop = [&](const scheduling_resource& output) { return plan.run({.function = "imaging_sensor_develop"}, output, {.resources = {raw, scene}, .records = {Record{capture}}}); };
        const auto developed = [&] { return develop(as_role(imaging_sensor_role_developed, plane(scheduling_format_rgba16_float, width, height))); };
        (width == request.width && height == request.height) ? develop(picture) : plan.run({.function = "imaging_sensor_resolve"}, picture, {.resources = {developed()}});
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_sensor_plan(const imaging_sensor_capture* capture, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*capture, *request); }, storage, size, refusal);
}
