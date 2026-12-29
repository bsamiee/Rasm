#include "fields.h"

#include <algorithm>
#include <cstdint>
#include <expected>
#include <limits>
#include <ranges>
#include <utility>

#include "data/parameters/vectors.h"
#include "graphics/imaging/filters/downsampling.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/fields/preparation.h"
#include "graphics/shading/textures.h"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

namespace {

using scheduling::every;
using scheduling::fields_of;
using scheduling::Plan;
using scheduling::Record;
using scheduling::within;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto grid_of(const imaging_field_picture& picture, const scheduling_request& request, const scheduling_resource& mip) -> field_grid {
    const auto length = [](float stated, std::uint32_t pixels, float share) static { return stated > 0.0F ? stated : static_cast<float>(pixels) / share; };
    const packed_float2 shown{picture.window.z > 0.0F ? picture.window.z : 1.0F, picture.window.w > 0.0F ? picture.window.w : 1.0F};
    const packed_float2 whole{length(picture.canvas.extent.x, request.width, shown.x), length(picture.canvas.extent.y, request.height, shown.y)};
    const auto step = whole * shown / packed_float2{static_cast<float>(mip.extent[0]), static_cast<float>(mip.extent[1])};
    const auto start = whole * picture.window.xy + 0.5F * step;
    return {
        .origin = {.x = start.x, .y = start.y},
        .across = {.x = step.x},
        .down = {.y = step.y},
        .extent = whole,
        .right = {.x = picture.across == shading_texture_wrap_periodic ? whole.x : 0.0F},
        .below = {.y = picture.down == shading_texture_wrap_periodic ? whole.y : 0.0F},
        .stretch = 1.0F,
        .time = picture.canvas.time,
        .shutter = picture.canvas.shutter
    };
}

auto planned(const imaging_field_picture& picture, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto fields = fields_of(picture.fields);
    return every(within_limits(picture, picture.canvas.shutter, picture.levels),
        within("window.left", picture.window.x, 0.0, 1.0),
        within("window.top", picture.window.y, 0.0, 1.0),
        within("window.width", picture.window.z, 0.0, 1.0),
        within("window.height", picture.window.w, 0.0, 1.0),
        within("fields.pictures", fields.header.pictures, 0.0, std::numeric_limits<std::uint64_t>::digits - imaging_field_role_followed))
        .transform([&] {
            Plan plan{request, imaging_field_role_picture};
            auto content = plan.picture(scheduling_format_any);
            content.levels = picture.levels;
            const auto drawn = plan.result(imaging_field_role_picture, content);
            const auto handles = fields.handles(plan, imaging_field_role_followed, 0U);
            const Record chain{fields};
            const auto kinds = fields.kinds();
            const field_output output{.texture = 0U, .holds = picture.holds, .lane = picture.lane};
            std::ranges::for_each(std::views::indices(std::max(content.levels, 1U)), [&](std::uint32_t level) {
                const auto mip = level_of(content, level);
                const scheduling_argument target{
                    .kind = scheduling_argument_kind_handle, .slot = 2U, .resource = std::to_underlying(drawn), .access = scheduling_access_written, .level = picture.levels > 1U ? level + 1U : 0U
                };
                plan.add({.function = "shading_fields_plane", .grid = {mip.extent[0], mip.extent[1], 1U}, .cut = scheduling_axis_flags_all},
                    {target},
                    {.records = {chain, Record{grid_of(picture, request, mip)}, Record{output}}, .constants = {kinds}, .handles = handles});
            });
            return plan;
        });
}

}

// --- [INTERFACE]

SCHEDULING_PLAN(imaging_field, imaging_field_picture, picture)

}

#pragma clang assume_nonnull end
