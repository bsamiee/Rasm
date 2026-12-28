#include "scanning.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <utility>

#include "graphics/imaging/filters/downsampling.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "scanning.hpp"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

constexpr auto smallest = double{std::numeric_limits<float>::min()};
constexpr auto unbounded = std::numeric_limits<double>::max();

// --- [OPERATIONS] ----------------------------------------------------------------------

auto pictured(std::uint32_t columns, std::uint32_t rows, const packed_float2& size) -> std::expected<void, scheduling_refusal> {
    constexpr double longest_side = 16384.0;
    return within("columns", columns, 1.0, longest_side).and_then([&] { return within("rows", rows, 1.0, longest_side); }).and_then([&] {
        return within("size", double{std::min(size.x, size.y)}, smallest, unbounded);
    });
}

auto captured(Plan& plan, const scheduling_request& request, const char* function, const Record& record, const scheduling_resource& sheet, float deviation) -> void {
    const auto reflectance = plan.supplied(imaging_scan_role_reflectance, plane(scheduling_format_any, sheet.extent[0], sheet.extent[1]));
    const auto relief = plan.supplied(imaging_scan_role_relief, plane(scheduling_format_any, sheet.extent[0], sheet.extent[1]));
    plan.run({.function = function},
        as_role(imaging_scan_role_picture, plane(scheduling_format_any, request.width, request.height)),
        {.resources = {softenable(plan, reflectance, sheet, deviation), relief}, .records = {record}});
}

auto densest(std::uint32_t columns, std::uint32_t rows, const packed_float2& size) -> float { return std::max(static_cast<float>(columns) / size.x, static_cast<float>(rows) / size.y); }

auto planned(const Scanned_picture& scanned, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& [scan, columns, rows] = scanned;
    return pictured(columns, rows, scan.size)
        .and_then([&] { return within("scan.texel_size", double{scan.texel_size}, smallest, unbounded); })
        .and_then([&] { return within("scan.gutter_reach", double{scan.gutter_reach}, scan.gutter > 0.0F ? smallest : 0.0, unbounded); })
        .and_then([&] { return within("scan.white", double{scan.white}, double{scan.black} + smallest, unbounded); })
        .transform([&] {
            Plan plan{request, imaging_scan_role_picture};
            const float widest = std::hypot(scan.texel_size, scan.focus * (scan.gutter + scan.lift));
            captured(plan, request, "imaging_scan", Record{scan}, plane(scheduling_format_rgba16_float, columns, rows), widest * densest(columns, rows, scan.size));
            return plan;
        });
}

auto planned(const Photographed_page& photographed, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& [photograph, columns, rows] = photographed;
    return pictured(columns, rows, photograph.size)
        .and_then([&] { return within("photograph.distance", double{photograph.distance}, smallest, unbounded); })
        .and_then([&] { return within("photograph.reach", double{photograph.reach}, photograph.rise > 0.0F ? smallest : 0.0, unbounded); })
        .transform([&] {
            constexpr float grazing = 0.1F;
            Plan plan{request, imaging_scan_role_picture};
            const float slant = std::max(std::cos(photograph.tilt + (0.5F * photograph.view)), grazing);
            const float farthest = photograph.distance * std::cos(photograph.tilt) / slant;
            const float pixel = 2.0F * std::tan(0.5F * photograph.view) / static_cast<float>(std::max(request.width, request.height));
            const float widest = std::hypot(farthest * pixel, photograph.focus * std::abs(farthest - photograph.distance)) / slant;
            captured(plan, request, "imaging_page_photograph", Record{photograph}, plane(scheduling_format_rgba16_float, columns, rows), widest * densest(columns, rows, photograph.size));
            return plan;
        });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_scan_plan(const Scanned_picture* scanned, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*scanned, *request); }, storage, size, refusal);
}

extern "C" auto imaging_page_photograph_plan(const Photographed_page* photographed, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*photographed, *request); }, storage, size, refusal);
}
