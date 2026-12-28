#include "slit_scan.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::every;
using scheduling::forgetting;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::sized;
using scheduling::standing_whole;
using scheduling::supplies;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const imaging_slit_scan& scan, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return every(sized(request), supplies(request, imaging_slit_scan_role_picture, "picture"), within_limits(scan)).transform([&] {
        const auto width = static_cast<float>(request.width);
        const auto height = static_cast<float>(request.height);
        const auto side = std::min(width, height);
        const auto snapped = [](float part) static { return std::abs(part) < 0x1p-20F ? 0.0F : part; };
        const auto along = snapped(std::cos(scan.direction));
        const auto down = snapped(std::sin(scan.direction));
        const packed_float2 slit{std::round(scan.slit.x * width), std::round(scan.slit.y * height)};
        const auto place = (along * slit.x) + (down * slit.y);
        const auto behind = std::ceil(std::max(place - std::min(along * width, 0.0F) - std::min(down * height, 0.0F), 0.0F));
        const auto ahead = std::ceil(std::max(std::max(along * width, 0.0F) + std::max(down * height, 0.0F) - place, 0.0F));
        const auto band = scan.band * side;
        const auto counted = [](float pixels) static { return static_cast<std::uint32_t>(std::clamp(std::ceil(pixels - 0x1p-8F), 1.0F, float{shading_grid_longest_side})); };
        const auto length = counted(std::min(band, ahead) + (scan.opening > 0.0F ? behind : 0.0F));
        const auto breadth = counted((std::abs(down) * width) + (std::abs(along) * height));
        const auto strip = double{scan.speed} * double{side} * double{scan.interval};
        const auto number = scan.interval > 0.0F ? std::round(double{scan.time} / double{scan.interval}) : 0.0;
        const auto laid = [&](double pictures) { return std::floor(strip * std::max(pictures, 0.0)); };
        const auto added = std::min(laid(number) - laid(number - 1.0), static_cast<double>(length));
        const imaging_slit_pass pass{
            .way = {along, down},
            .slit = slit,
            .lowest = std::min(-down * width, 0.0F) + std::min(along * height, 0.0F),
            .opened = std::min(static_cast<float>(std::round(double{scan.opening} * laid(number))), behind),
            .band = band,
            .within = static_cast<float>(std::max(added - double{ahead}, 0.0)),
            .added = static_cast<std::uint32_t>(added)
        };
        Plan plan{request, imaging_slit_scan_role_shown};
        const auto any = plan.picture(scheduling_format_any);
        const auto picture = plan.supplied(imaging_slit_scan_role_picture, any);
        const auto content = standing_whole(plane(scheduling_format_rgba16_float, length, breadth));
        const auto lasting = strip > 0.0 ? (static_cast<double>(length) / strip) + 1.0 : 0.0;
        const auto strips = plan.kept(0U, as_role(imaging_slit_scan_role_strips, forgetting(content, lasting)));
        const Record record{pass};
        plan.update({.function = "imaging_slit_strips", .grid = {length, breadth, 1U}, .cut = scheduling_axis_flags_all},
            strips.next,
            {.resources = {picture, strips.previous}, .records = {record}},
            scheduling_access_written);
        plan.output({.function = "imaging_slit_scan_shown"}, as_role(imaging_slit_scan_role_shown, any), {.resources = {picture, strips.next}, .records = {record}});
        return plan;
    });
}

}

// --- [INTERFACE]

extern "C" auto imaging_slit_scan_plan(const imaging_slit_scan* scan, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*scan, *request); }, storage, size, refusal);
}

}
