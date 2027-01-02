#include "sensors.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <expected>
#include <vector>

#include "graphics/imaging/filters/resizing.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/kernel.h"

namespace graphics::imaging {

namespace {

using scheduling::around;
using scheduling::as_role;
using scheduling::every;
using scheduling::inside_whole;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reach;
using scheduling::Record;
using scheduling::Resource;
using scheduling::standing_whole;
using scheduling::texels;
using scheduling::whole_of;
using scheduling::within;
using scheduling::within_limits;

// --- [TYPES] ---------------------------------------------------------------------------

struct Side {
    std::uint32_t first;
    std::uint32_t count;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto sensels_under(std::uint32_t origin, std::uint32_t pixels, std::uint32_t whole, std::uint32_t sensels) -> Side {
    const auto first = std::uint64_t{origin} * sensels / whole;
    const auto end = ((std::uint64_t{origin} + pixels) * sensels + whole - 1U) / whole;
    return {.first = static_cast<std::uint32_t>(first), .count = static_cast<std::uint32_t>(end - first)};
}

auto planned(const imaging_sensor_capture& stated, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto whole = whole_of(stated, request);
    const auto& sensor = stated.sensor;
    return every(scheduling::sized(request),
        within_limits(stated, stated.height, sensor.pitch, sensor.well, sensor.speed, stated.exposure.sensitivity, stated.rows, sensor.efficiency, sensor.doubling, sensor.bits, sensor.excess))
        .and_then([&] {
            const auto rows = stated.rows > 0U ? static_cast<double>(stated.rows)
                                               : std::clamp(std::round(1.0e+6 * double{stated.height} / double{stated.sensor.pitch}), 1.0, static_cast<double>(std::max(whole.y, 1U)));
            const auto width = whole.y > 0U ? std::round(rows * whole.x / whole.y) : 0.0;
            return every(within("rows", width, 1.0, shading_grid_longest_side), inside_whole(stated, request)).transform([&] {
                Plan plan{request, imaging_sensor_role_picture};
                auto capture = stated;
                capture.rows = static_cast<std::uint32_t>(rows);
                capture.whole = {.x = static_cast<std::uint32_t>(width), .y = capture.rows};
                const auto across = sensels_under(stated.origin.x, request.width, whole.x, capture.whole.x);
                const auto down = sensels_under(stated.origin.y, request.height, whole.y, capture.whole.y);
                capture.origin = {.x = across.first, .y = down.first};
                const std::vector records{Record{capture}, Record{stated.origin, whole}};
                const bool joined = capture.whole.x != whole.x || capture.whole.y != whole.y;
                const auto pixels = std::max(static_cast<float>(whole.x) / static_cast<float>(capture.whole.x), static_cast<float>(whole.y) / static_cast<float>(capture.whole.y));
                const auto beside = joined ? around(texels(pixels)) : Reach{};
                const auto layered = capture.sensor.filter == imaging_sensor_filter_layered;
                const auto mosaic = !layered && capture.sensor.filter != imaging_sensor_filter_none;
                const auto picture = plan.picture();
                const auto scene = plan.supplied(imaging_sensor_role_scene);
                const auto meant = [&] {
                    const auto columns = standing_whole(plane(scheduling_format_rgba32_float, request.width, 1U));
                    return resized(plan, scene, picture, as_role(imaging_sensor_role_columns, columns));
                };
                const bool smears = (capture.sensor.quantity == imaging_sensor_quantity_light && capture.sensor.smear > 0.0F) || plan.wants(imaging_sensor_role_columns);
                const auto smear = plan.holds(imaging_sensor_role_columns) ? plan.supplied(imaging_sensor_role_columns, standing_whole(plane(scheduling_format_any, 0U, 0U)))
                                   : smears                                ? meant()
                                                                           : Resource::none;
                const auto raw = plan.run({.function = "imaging_sensor_expose"},
                    as_role(imaging_sensor_role_raw, plane(layered ? scheduling_format_rgba32_float : scheduling_format_r32_float, across.count, down.count)),
                    {.resources = {scene, plan.supplied(imaging_sensor_role_infrared), plan.supplied(imaging_sensor_role_lamp), smear},
                        .records = records,
                        .constants = {scheduling::constant(imaging_sensor_constant_local_columns, smears && !plan.holds(imaging_sensor_role_columns))},
                        .reach = {beside, beside, beside, Reach{}}});
                const auto neighbors = mosaic ? around(texels(float{imaging_sensor_radius} * pixels)) : Reach{};
                const auto developed = as_role(imaging_sensor_role_developed, plane(scheduling_format_rgba16_float, across.count, down.count));
                const bool shown = plan.wants(imaging_sensor_role_picture);
                const bool direct = shown && !joined && !plan.holds(imaging_sensor_role_developed);
                const std::array outputs{direct ? picture : developed, direct && plan.wants(imaging_sensor_role_developed) ? developed : scheduling_resource{}};
                const auto made = plan.run({.function = "imaging_sensor_develop"}, outputs, {.resources = {raw, scene}, .records = records, .reach = {neighbors, beside}});
                const auto resolved = [&] { return plan.run({.function = "imaging_sensor_resolve"}, picture, {.resources = {made.front()}, .records = records, .reach = {beside}}); };
                plan.deliver(imaging_sensor_role_picture, shown && !direct ? resolved() : made.front());
                return plan;
            });
        });
}

}

SCHEDULING_PLAN(imaging_sensor, imaging_sensor_capture, capture)

}
