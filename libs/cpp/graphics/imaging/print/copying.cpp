#include "copying.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>
#include <tuple>

#include "data/outcomes/borrowed.hpp"
#include "graphics/imaging/filters/downsampling.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/kernel.h"
#include "proof.h"

namespace graphics::imaging {

namespace {

using data::outcomes::borrowed;
using scheduling::as_role;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SOFTENING]

auto softenable(Plan& plan, Resource picture, const scheduling_resource& content, float deviation) -> Resource {
    constexpr float pointed = 0.6F;
    const auto levels = static_cast<std::uint32_t>(std::ceil(std::log2(std::max(deviation / pointed, 1.0F)))) + 2U;
    return deviation > pointed && picture != Resource::none ? downsampled(plan, picture, content, levels) : picture;
}

// --- [SCANNER_AND_PHONE]

auto pictured(std::uint32_t columns, std::uint32_t rows, const packed_float2& size) -> std::expected<void, scheduling_refusal> {
    return every(within("columns", columns, 1.0, grid_longest_side), within("rows", rows, 1.0, grid_longest_side)).and_then([&] {
        return within("size", std::min(size.x, size.y), least_normal, greatest_finite);
    });
}

auto captured(Plan& plan, const char* function, const Record& record, const scheduling_resource& sheet, float deviation) -> void {
    const auto reflectance = plan.supplied(imaging_scan_role_reflectance, plane(scheduling_format_any, sheet.extent[0], sheet.extent[1]));
    const auto relief = plan.supplied(imaging_scan_role_relief, plane(scheduling_format_any, sheet.extent[0], sheet.extent[1]));
    plan.output(
        {.function = function}, as_role(imaging_scan_role_picture, plan.picture(scheduling_format_any)), {.resources = {softenable(plan, reflectance, sheet, deviation), relief}, .records = {record}});
}

auto densest(std::uint32_t columns, std::uint32_t rows, const packed_float2& size) -> float { return std::max(static_cast<float>(columns) / size.x, static_cast<float>(rows) / size.y); }

auto planned(const Scanned_picture& scanned, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& [scan, keys, columns, rows] = scanned;
    const auto moved = borrowed(keys.first, keys.count);
    return pictured(columns, rows, scan.size)
        .and_then([&] {
            return every(within("scan.texel_size", scan.texel_size, least_normal, greatest_finite),
                within("scan.gutter_reach", scan.gutter_reach, scan.gutter > 0.0F ? least_normal : 0.0, greatest_finite),
                within("scan.white", scan.white, double{scan.black} + least_normal, greatest_finite));
        })
        .and_then([&] { return within("keys", moved.size(), 0.0, double{scan_key_limit}); })
        .transform([&] {
            Plan plan{request, imaging_scan_role_picture};
            const float widest = std::hypot(scan.texel_size, scan.focus * (scan.gutter + scan.lift));
            auto held = scan;
            held.key_count = static_cast<std::uint32_t>(moved.size());
            captured(plan, "imaging_scan", Record{held, moved}, plane(scheduling_format_rgba16_float, columns, rows), widest * densest(columns, rows, scan.size));
            return plan;
        });
}

auto planned(const Photographed_page& photographed, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& [photograph, columns, rows] = photographed;
    return pictured(columns, rows, photograph.size)
        .and_then([&] {
            return every(within("photograph.distance", photograph.distance, least_normal, greatest_finite),
                within("photograph.reach", photograph.reach, photograph.rise > 0.0F ? least_normal : 0.0, greatest_finite));
        })
        .transform([&] {
            constexpr float grazing = 0.1F;
            Plan plan{request, imaging_scan_role_picture};
            const float slant = std::max(std::cos(photograph.tilt + (0.5F * photograph.view)), grazing);
            const float farthest = photograph.distance * std::cos(photograph.tilt) / slant;
            const float pixel = 2.0F * std::tan(0.5F * photograph.view) / static_cast<float>(std::max(request.width, request.height));
            const float widest = std::hypot(farthest * pixel, photograph.focus * std::abs(farthest - photograph.distance)) / slant;
            captured(plan, "imaging_page_photograph", Record{photograph}, plane(scheduling_format_rgba16_float, columns, rows), widest * densest(columns, rows, photograph.size));
            return plan;
        });
}

// --- [COPIER]

auto planned(const Imaging_copy_run& run, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr double most_copies = 64.0;
    const auto& [machine, copies, columns, rows] = run;
    return every(within("copies", copies, 1.0, most_copies),
        within("columns", columns, 1.0, grid_longest_side),
        within("rows", rows, 1.0, grid_longest_side),
        within("machine.texel_size", machine.texel_size, least_normal, greatest_finite),
        within("machine.enlargement", machine.enlargement, least_normal, greatest_finite),
        within("machine.drum_length", machine.drum_length, machine.scars.spacing > 0.0F ? least_normal : 0.0, greatest_finite))
        .transform([&] {
            Plan plan{request, imaging_copy_role_picture};
            const auto original = plan.supplied(imaging_copy_role_original, plane(scheduling_format_any, columns, rows));
            const auto charged = plan.picture(scheduling_format_r16_float);
            const scheduling_resource toner{.kind = scheduling_resource_kind_planes, .format = scheduling_format_rgba16_float, .extent = {request.width, request.height, 2U}};
            const float widest = std::max({machine.blur, machine.starvation > 0.0F ? machine.starvation_reach : 0.0F, machine.stray_reach}) / machine.texel_size;
            const auto reduction = std::max(static_cast<float>(columns) / static_cast<float>(request.width), static_cast<float>(rows) / static_cast<float>(request.height)) / machine.enlargement;
            const auto glass = softenable(plan, original, plane(scheduling_format_rgba16_float, columns, rows), reduction > 1.0F ? reduction : 0.0F);
            std::ignore = std::ranges::fold_left(std::views::indices(run.copies), glass, [&](Resource held, std::uint32_t copy) {
                const bool last = copy + 1U == copies;
                auto turn = machine;
                turn.seed.draw += copy;
                const auto charge = plan.run({.function = "imaging_copy_exposure"}, last ? as_role(imaging_copy_role_charge, charged) : charged, {.resources = {held}, .records = {Record{turn}}});
                const std::array laid{
                    !last                                   ? plan.picture(scheduling_format_rgba16_float)
                    : plan.wants(imaging_copy_role_picture) ? as_role(imaging_copy_role_picture, plan.picture(scheduling_format_any))
                                                            : scheduling_resource{},
                    last && plan.wants(imaging_copy_role_toner) ? as_role(imaging_copy_role_toner, toner) : scheduling_resource{}
                };
                return plan
                    .run({.function = "imaging_copy_toner", .grid = {request.width, request.height, 1U}, .cut = scheduling_axis_flags_all},
                        laid,
                        {.resources = {softenable(plan, charge, charged, widest)}, .records = {Record{turn}}})
                    .front();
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
