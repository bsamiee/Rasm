#include "copying.h"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <expected>
#include <ranges>
#include <span>
#include <tuple>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/vectors.h"
#include "graphics/imaging/analysis/pyramids.h"
#include "graphics/imaging/analysis/pyramids.hxx"
#include "graphics/imaging/camera/lens.h"
#include "graphics/imaging/filters/downsampling.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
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
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SOFTENING]

auto softenable(Plan& plan, Resource picture, const scheduling_resource& content, float deviation) -> Resource {
    constexpr float pointed = 0.6F;
    const auto levels = static_cast<std::uint32_t>(std::ceil(std::log2(std::max(deviation / pointed, 1.0F)))) + 2U;
    return deviation > pointed && picture != Resource::none ? downsampled(plan, picture, content, levels) : picture;
}

// --- [CAPTURES]

auto pictured(const scheduling_request& request, std::uint32_t columns, std::uint32_t rows, const packed_float2& size) -> std::expected<void, scheduling_refusal> {
    return every(scheduling::sized(request),
        scheduling::supplies(request, imaging_scan_role_reflectance, "reflectance"),
        within("columns", columns, 1.0, shading_grid_longest_side),
        within("rows", rows, 1.0, shading_grid_longest_side),
        within("size", std::min(size.x, size.y), least_normal, greatest_finite));
}

auto densest(const scheduling_resource& content, const packed_float2& size) -> float {
    return std::max(static_cast<float>(content.extent[0]) / size.x, static_cast<float>(content.extent[1]) / size.y);
}

auto planned(const imaging_scanned_picture& stated, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr double most_copies = 64.0;
    const auto& [given, copies, keys, machine, columns, rows] = stated;
    const auto moved = borrowed(keys);
    const auto copier = borrowed(machine);
    const packed_float2 page{static_cast<float>(request.width) * given.texel_size, static_cast<float>(request.height) * given.texel_size};
    auto scan = given;
    scan.size = std::min(given.size.x, given.size.y) > 0.0F ? given.size : page;
    const bool wavers = scan.drag > 0.0F || scan.sway > 0.0F || scan.banding > 0.0F;
    return every(pictured(request, columns, rows, scan.size),
        within("scan.texel_size", scan.texel_size, least_normal, greatest_finite),
        within("scan.enlargement", scan.enlargement, least_normal, greatest_finite),
        within("scan.gutter_reach", scan.gutter_reach, scan.gutter > 0.0F ? least_normal : 0.0, greatest_finite),
        within("scan.lamp", scan.lamp, least_normal, greatest_finite),
        within("scan.drag_length", scan.drag_length, wavers ? least_normal : 0.0, greatest_finite),
        within("scan.streak_width", scan.streak_width, scan.streaks > 0.0F ? least_normal : 0.0, greatest_finite),
        within("scan.wipes.width", scan.wipes.width, scan.wipes.amount > 0.0F ? least_normal : 0.0, greatest_finite),
        within("scan.wipes.length", scan.wipes.length, scan.wipes.amount > 0.0F ? least_normal : 0.0, greatest_finite),
        within("scan.white", scan.white, double{scan.black} + least_normal, greatest_finite),
        within("keys", moved.size(), 0.0, double{imaging_scan_key_limit}),
        within("copies", copies, copier ? 1.0 : 0.0, most_copies))
        .and_then([&] {
            return each_row(copier, [](const imaging_photocopier& drum, std::uint32_t) static {
                return every(within_limits(drum, drum.exposure),
                    within("copier.grain_size", drum.grain_size, drum.grain > 0.0F ? least_normal : 0.0, greatest_finite),
                    within("copier.drum_length", drum.drum_length, drum.scars.spacing > 0.0F ? least_normal : 0.0, greatest_finite));
            });
        })
        .transform([&] {
            Plan plan{request, imaging_scan_role_picture};
            const auto sheet = plane(scheduling_format_any, columns, rows);
            const auto original = plan.supplied(imaging_scan_role_reflectance, sheet);
            const auto relief = plan.supplied(imaging_scan_role_relief, sheet);
            const auto charged = plan.picture(scheduling_format_r16_float);
            const auto paper = plan.picture(scheduling_format_rgba16_float);
            const auto output = as_role(imaging_scan_role_picture, plan.picture());
            const float widest = std::hypot(scan.texel_size / scan.enlargement, scan.focus * (scan.gutter + scan.lift));
            const auto scanned = [&](Resource picture, std::uint32_t copy) {
                const bool last = copy + 1U == copies;
                const auto content = copy == 0U ? plane(scheduling_format_rgba16_float, columns, rows) : paper;
                const auto motion = copy == 0U ? moved : std::span<const imaging_scan_key>{};
                auto turn = scan;
                turn.seed.draw += copy;
                turn.size = copy == 0U ? scan.size : page;
                auto exposure = turn;
                exposure.key_count = static_cast<std::uint32_t>(motion.size());
                const auto charge = last ? as_role(imaging_scan_role_charge, charged) : charged;
                const auto read = plan.run({.function = "imaging_scan"},
                    copier ? charge : output,
                    {.resources = {softenable(plan, picture, content, widest * densest(content, turn.size)), copy == 0U ? relief : Resource::none},
                        .records = {Record{exposure, motion}},
                        .constants = {constant(imaging_scan_constant_charging, copier.has_value())}});
                const auto printed = [&](const imaging_photocopier& drum) {
                    const float reach = std::max({drum.blur, drum.starvation > 0.0F ? drum.starvation_reach : 0.0F, drum.stray_reach}) / scan.texel_size;
                    return plan.run({.function = "imaging_copy_toner"}, last ? output : paper, {.resources = {softenable(plan, read, charged, reach)}, .records = {Record{drum}, Record{turn}}});
                };
                return copier.transform(printed).value_or(read);
            };
            std::ignore = std::ranges::fold_left(std::views::indices(copier ? copies : 1U), original, scanned);
            return plan;
        });
}

auto planned(imaging_page_photograph photograph, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    auto& focus = photograph.focus;
    return every(pictured(request, photograph.columns, photograph.rows, photograph.size),
        within_limits(photograph, photograph.distance, focus.focal_length, focus.f_number, focus.sensor_height),
        within("reach", photograph.reach, photograph.rise > 0.0F ? least_normal : 0.0, greatest_finite))
        .transform([&] {
            constexpr float grazing = 0.1F;
            Plan plan{request, imaging_scan_role_picture};
            const auto sheet = plane(scheduling_format_any, photograph.columns, photograph.rows);
            const auto content = plane(scheduling_format_rgba16_float, photograph.columns, photograph.rows);
            const auto relief = plan.supplied(imaging_scan_role_relief, sheet);
            const auto highest = relief != Resource::none ? reduced(plan, relief, content, most_levels(content) - 1U, {.reduction = imaging_pyramid_reduction_greatest}) : Resource::none;
            auto& projection = photograph.projection;
            const float height = focus.sensor_height / focus.focal_length;
            const float width = height * static_cast<float>(request.width) / static_cast<float>(request.height);
            projection.width = request.width;
            projection.height = request.height;
            projection.size = std::min(projection.size.x, projection.size.y) > 0.0F ? projection.size : packed_float2{width, height};
            focus.distance = focus.distance > 0.0F ? focus.distance : photograph.distance;
            const float widest_angle = std::atan(0.5F * std::max(projection.size.x, projection.size.y));
            const float slant = std::max(std::cos(photograph.tilt + widest_angle), grazing);
            const float farthest = photograph.distance * std::cos(photograph.tilt) / slant;
            const float pixel = farthest * projection.size.y / static_cast<float>(request.height);
            const float blur = imaging_lens_spread(focus) * std::abs((1.0F / focus.distance) - (1.0F / farthest)) * static_cast<float>(request.height);
            const float deviation = pixel * std::hypot(1.0F, blur) / slant * densest(content, photograph.size);
            const auto seen = [&](Resource picture) { return softenable(plan, picture, content, deviation); };
            const auto handed = [&](std::uint32_t role) { return seen(plan.supplied(role, sheet)); };
            plan.output({.function = "imaging_page_photograph"},
                as_role(imaging_scan_role_picture, plan.picture()),
                {.resources = {handed(imaging_scan_role_reflectance), seen(relief), handed(imaging_scan_role_specular), handed(imaging_scan_role_transmission), highest},
                    .records = {Record{photograph}}});
            return plan;
        });
}

}

SCHEDULING_PLAN(imaging_scan, imaging_scanned_picture, scanned)

SCHEDULING_PLAN(imaging_page_photograph, imaging_page_photograph, photograph)

}
