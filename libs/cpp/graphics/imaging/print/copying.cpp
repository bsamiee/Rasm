#include "copying.h"

#include <algorithm>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>
#include <span>
#include <tuple>

#include "data/outcomes/borrowed.hpp"
#include "graphics/imaging/analysis/pyramids.h"
#include "graphics/imaging/analysis/pyramids.hpp"
#include "graphics/imaging/camera/lens.h"
#include "graphics/imaging/filters/downsampling.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/kernel.h"

namespace graphics::imaging {

namespace {

using data::outcomes::borrowed;
using scheduling::as_role;
using scheduling::constant;
using scheduling::each_row;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [TYPES] ---------------------------------------------------------------------------

struct Laid_picture {
    Resource picture;
    Resource relief;
    scheduling_resource content;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SOFTENING]

auto softenable(Plan& plan, Resource picture, const scheduling_resource& content, float deviation) -> Resource {
    constexpr float pointed = 0.6F;
    const auto levels = static_cast<std::uint32_t>(std::ceil(std::log2(std::max(deviation / pointed, 1.0F)))) + 2U;
    return deviation > pointed && picture != Resource::none ? downsampled(plan, picture, content, levels) : picture;
}

// --- [CAPTURES]

auto pictured(std::uint32_t columns, std::uint32_t rows, const packed_float2& size) -> std::expected<void, scheduling_refusal> {
    return every(within("columns", columns, 1.0, grid_longest_side), within("rows", rows, 1.0, grid_longest_side), within("size", std::min(size.x, size.y), least_normal, greatest_finite));
}

auto densest(const scheduling_resource& content, const packed_float2& size) -> float {
    return std::max(static_cast<float>(content.extent[0]) / size.x, static_cast<float>(content.extent[1]) / size.y);
}

auto scanned(Plan& plan, Imaging_scan scan, std::span<const Scan_key> moved, const Laid_picture& laid, const scheduling_resource& output, bool charging) -> Resource {
    const float widest = std::hypot(scan.texel_size / scan.enlargement, scan.focus * (scan.gutter + scan.lift));
    scan.key_count = static_cast<std::uint32_t>(moved.size());
    return plan.run({.function = "imaging_scan"},
        output,
        {.resources = {softenable(plan, laid.picture, laid.content, widest * densest(laid.content, scan.size)), laid.relief},
            .records = {Record{scan, moved}},
            .constants = {constant(scan_constant_charging, charging)}});
}

auto copied(Plan& plan, Imaging_scan scan, const Photocopier& copier, std::span<const Scan_key> moved, const Laid_picture& laid, bool last) -> Laid_picture {
    const auto charged = plan.picture(scheduling_format_r16_float);
    const auto page = plan.picture(scheduling_format_rgba16_float);
    const float widest = std::max({copier.blur, copier.starvation > 0.0F ? copier.starvation_reach : 0.0F, copier.stray_reach}) / scan.texel_size;
    const auto charge = scanned(plan, scan, moved, laid, last ? as_role(imaging_scan_role_charge, charged) : charged, true);
    const auto picture = plan.run({.function = "imaging_copy_toner"},
        last ? as_role(imaging_scan_role_picture, plan.picture(scheduling_format_any)) : page,
        {.resources = {softenable(plan, charge, charged, widest)}, .records = {Record{copier}, Record{scan}}});
    return {.picture = picture, .relief = Resource::none, .content = page};
}

auto planned(const Scanned_picture& stated, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr double most_copies = 64.0;
    const auto& [given, keys, machine, copies, columns, rows] = stated;
    const auto moved = borrowed(keys.first, keys.count);
    const auto copiers = borrowed(machine, 1UZ);
    const packed_float2 page{static_cast<float>(request.width) * given.texel_size, static_cast<float>(request.height) * given.texel_size};
    auto scan = given;
    scan.size = std::min(scan.size.x, scan.size.y) > 0.0F ? scan.size : page;
    return every(pictured(columns, rows, scan.size),
        within("scan.texel_size", scan.texel_size, least_normal, greatest_finite),
        within("scan.enlargement", scan.enlargement, least_normal, greatest_finite),
        within("scan.gutter_reach", scan.gutter_reach, scan.gutter > 0.0F ? least_normal : 0.0, greatest_finite),
        within("scan.lamp", scan.lamp, least_normal, greatest_finite),
        within("scan.white", scan.white, double{scan.black} + least_normal, greatest_finite),
        within("keys", moved.size(), 0.0, double{scan_key_limit}),
        within("copies", copies, copiers.empty() ? 0.0 : 1.0, most_copies))
        .and_then([&] {
            return each_row(
                copiers, [](const Photocopier& copier, std::uint32_t) { return within("copier.drum_length", copier.drum_length, copier.scars.spacing > 0.0F ? least_normal : 0.0, greatest_finite); });
        })
        .transform([&] {
            Plan plan{request, imaging_scan_role_picture};
            const auto sheet = plane(scheduling_format_any, columns, rows);
            const Laid_picture original{
                .picture = plan.supplied(imaging_scan_role_reflectance, sheet),
                .relief = plan.supplied(imaging_scan_role_relief, sheet),
                .content = plane(scheduling_format_rgba16_float, columns, rows)
            };
            const auto repeated = [&](const Photocopier& copier) {
                return std::ranges::fold_left(std::views::indices(copies), original, [&](const Laid_picture& laid, std::uint32_t copy) {
                    auto turn = scan;
                    turn.seed.draw += copy;
                    turn.size = copy > 0U ? page : scan.size;
                    return copied(plan, turn, copier, copy > 0U ? std::span<const Scan_key>{} : moved, laid, copy + 1U == copies);
                });
            };
            std::ignore = copiers.empty() ? scanned(plan, scan, moved, original, as_role(imaging_scan_role_picture, plan.picture(scheduling_format_any)), false) : repeated(copiers.front()).picture;
            return plan;
        });
}

auto focused(Imaging_page_photograph photograph, const scheduling_request& request) -> Imaging_page_photograph {
    auto& projection = photograph.projection;
    auto& focus = photograph.focus;
    const float height = focus.sensor_height / focus.focal_length;
    const float width = height * static_cast<float>(request.width) / static_cast<float>(request.height);
    projection.width = request.width;
    projection.height = request.height;
    projection.size = std::min(projection.size.x, projection.size.y) > 0.0F ? projection.size : packed_float2{width, height};
    focus.distance = focus.distance > 0.0F ? focus.distance : photograph.distance;
    return photograph;
}

auto planned(const Photographed_page& photographed, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& [stated, columns, rows] = photographed;
    const auto photograph = focused(stated, request);
    const auto& focus = photograph.focus;
    return every(pictured(columns, rows, photograph.size),
        within("photograph.distance", photograph.distance, least_normal, greatest_finite),
        within("photograph.focus.focal_length", focus.focal_length, least_normal, greatest_finite),
        within("photograph.focus.f_number", focus.f_number, least_normal, greatest_finite),
        within("photograph.focus.sensor_height", focus.sensor_height, least_normal, greatest_finite),
        within("photograph.reach", photograph.reach, photograph.rise > 0.0F ? least_normal : 0.0, greatest_finite))
        .transform([&] {
            constexpr float grazing = 0.1F;
            Plan plan{request, imaging_scan_role_picture};
            const auto sheet = plane(scheduling_format_any, columns, rows);
            const auto content = plane(scheduling_format_rgba16_float, columns, rows);
            const auto relief = plan.supplied(imaging_scan_role_relief, sheet);
            const auto halvings = static_cast<std::uint32_t>(std::bit_width(std::max(columns, rows))) - 1U;
            const auto highest = relief != Resource::none ? reduced(plan, relief, content, halvings, {.reduction = pyramid_reduction_greatest}) : Resource::none;
            const auto& projection = photograph.projection;
            const float widest_angle = std::atan(0.5F * std::max(projection.size.x, projection.size.y));
            const float slant = std::max(std::cos(photograph.tilt + widest_angle), grazing);
            const float farthest = photograph.distance * std::cos(photograph.tilt) / slant;
            const float pixel = farthest * projection.size.y / static_cast<float>(request.height);
            const float blur = lens_spread(focus) * std::abs((1.0F / focus.distance) - (1.0F / farthest)) * static_cast<float>(request.height);
            const float deviation = pixel * std::hypot(1.0F, blur) / slant * densest(content, photograph.size);
            const auto seen = [&](Resource picture) { return softenable(plan, picture, content, deviation); };
            const auto handed = [&](std::uint32_t role) { return seen(plan.supplied(role, sheet)); };
            plan.output({.function = "imaging_page_photograph"},
                as_role(imaging_scan_role_picture, plan.picture(scheduling_format_any)),
                {.resources = {handed(imaging_scan_role_reflectance), seen(relief), handed(imaging_scan_role_specular), handed(imaging_scan_role_transmission), highest},
                    .records = {Record{photograph}}});
            return plan;
        });
}

}

// --- [INTERFACE]

extern "C" auto imaging_scan_plan(const Scanned_picture* scanned, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*scanned, *request); }, storage, size, refusal);
}

extern "C" auto imaging_page_photograph_plan(const Photographed_page* photographed, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return scheduling::stated([&] { return planned(*photographed, *request); }, storage, size, refusal);
}

}
