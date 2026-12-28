#include "copying.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <ranges>
#include <tuple>

#include "graphics/imaging/filters/downsampling.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "proof.h"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::listed;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto longest_side = 16384.0;
constexpr auto smallest = double{std::numeric_limits<float>::min()};
constexpr auto unbounded = std::numeric_limits<double>::max();

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SOFTENING]

auto softenable(Plan& plan, Resource picture, const scheduling_resource& content, float deviation) -> Resource {
    constexpr float pointed = 0.6F;
    const auto levels = static_cast<std::uint32_t>(std::ceil(std::log2(std::max(deviation / pointed, 1.0F)))) + 2U;
    return deviation > pointed && picture != Resource::none ? downsampled(plan, picture, content, levels) : picture;
}

// --- [SCANNER_AND_PHONE]

auto pictured(std::uint32_t columns, std::uint32_t rows, const packed_float2& size) -> std::expected<void, scheduling_refusal> {
    return within("columns", columns, 1.0, longest_side).and_then([&] { return within("rows", rows, 1.0, longest_side); }).and_then([&] {
        return within("size", std::min(size.x, size.y), smallest, unbounded);
    });
}

auto captured(Plan& plan, const scheduling_request& request, const char* function, const Record& record, const scheduling_resource& sheet, float deviation) -> void {
    const auto reflectance = plan.supplied(imaging_scan_role_reflectance, plane(scheduling_format_any, sheet.extent[0], sheet.extent[1]));
    const auto relief = plan.supplied(imaging_scan_role_relief, plane(scheduling_format_any, sheet.extent[0], sheet.extent[1]));
    plan.output({.function = function},
        as_role(imaging_scan_role_picture, plane(scheduling_format_any, request.width, request.height)),
        {.resources = {softenable(plan, reflectance, sheet, deviation), relief}, .records = {record}});
}

auto densest(std::uint32_t columns, std::uint32_t rows, const packed_float2& size) -> float { return std::max(static_cast<float>(columns) / size.x, static_cast<float>(rows) / size.y); }

auto planned(const Scanned_picture& scanned, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& [scan, keys, columns, rows] = scanned;
    const auto moved = listed(keys.first, keys.count);
    return pictured(columns, rows, scan.size)
        .and_then([&] { return within("scan.texel_size", scan.texel_size, smallest, unbounded); })
        .and_then([&] { return within("scan.gutter_reach", scan.gutter_reach, scan.gutter > 0.0F ? smallest : 0.0, unbounded); })
        .and_then([&] { return within("scan.white", scan.white, double{scan.black} + smallest, unbounded); })
        .and_then([&] { return within("keys", moved.size(), 0.0, double{scan_key_limit}); })
        .transform([&] {
            Plan plan{request, imaging_scan_role_picture};
            const float widest = std::hypot(scan.texel_size, scan.focus * (scan.gutter + scan.lift));
            auto held = scan;
            held.key_count = static_cast<std::uint32_t>(moved.size());
            captured(plan, request, "imaging_scan", Record{held, moved}, plane(scheduling_format_rgba16_float, columns, rows), widest * densest(columns, rows, scan.size));
            return plan;
        });
}

auto planned(const Photographed_page& photographed, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& [photograph, columns, rows] = photographed;
    return pictured(columns, rows, photograph.size)
        .and_then([&] { return within("photograph.distance", photograph.distance, smallest, unbounded); })
        .and_then([&] { return within("photograph.reach", photograph.reach, photograph.rise > 0.0F ? smallest : 0.0, unbounded); })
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

// --- [COPIER]

auto planned(const Imaging_copy_run& run, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr double most_copies = 64.0;
    const auto& [machine, copies, columns, rows] = run;
    return within("copies", copies, 1.0, most_copies)
        .and_then([&] { return within("columns", columns, 1.0, longest_side); })
        .and_then([&] { return within("rows", rows, 1.0, longest_side); })
        .and_then([&] { return within("machine.texel_size", machine.texel_size, smallest, unbounded); })
        .and_then([&] { return within("machine.enlargement", machine.enlargement, smallest, unbounded); })
        .and_then([&] { return within("machine.drum_length", machine.drum_length, machine.scars.spacing > 0.0F ? smallest : 0.0, unbounded); })
        .transform([&] {
            Plan plan{request, imaging_copy_role_picture};
            const auto original = plan.supplied(imaging_copy_role_original, plane(scheduling_format_any, columns, rows));
            const auto charged = plane(scheduling_format_r16_float, request.width, request.height);
            const float widest = std::max({machine.blur, machine.starvation > 0.0F ? machine.starvation_reach : 0.0F, machine.stray_reach}) / machine.texel_size;
            const auto reduction = std::max(static_cast<float>(columns) / static_cast<float>(request.width), static_cast<float>(rows) / static_cast<float>(request.height)) / machine.enlargement;
            const auto glass = softenable(plan, original, plane(scheduling_format_rgba16_float, columns, rows), reduction > 1.0F ? reduction : 0.0F);
            std::ignore = std::ranges::fold_left(std::views::indices(run.copies), glass, [&](Resource held, std::uint32_t copy) {
                const bool last = copy + 1U == copies;
                auto turn = machine;
                turn.seed.draw += copy;
                const auto charge = plan.run({.function = "imaging_copy_exposure"}, last ? as_role(imaging_copy_role_charge, charged) : charged, {.resources = {held}, .records = {Record{turn}}});
                return plan.run({.function = "imaging_copy_toner"},
                    last ? as_role(imaging_copy_role_picture, plane(scheduling_format_any, request.width, request.height)) : plane(scheduling_format_rgba16_float, request.width, request.height),
                    {.resources = {softenable(plan, charge, charged, widest)}, .records = {Record{turn}}});
            });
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

extern "C" auto imaging_copy_plan(const Imaging_copy_run* run, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*run, *request); }, storage, size, refusal);
}
