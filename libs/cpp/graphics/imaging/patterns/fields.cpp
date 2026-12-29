#include "fields.h"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <ranges>
#include <utility>

#include "graphics/imaging/filters/downsampling.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/fields/preparation.h"
#include "graphics/shading/textures.h"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

namespace {

using scheduling::every;
using scheduling::Plan;
using scheduling::Record;
using scheduling::within;
using scheduling::within_limits;

// --- [TYPES] ---------------------------------------------------------------------------

struct Side {
    float whole;
    float start;
    float step;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto side(float length, float from, float share, std::uint32_t pixels, std::uint32_t samples) -> Side {
    const auto shown = share > 0.0F ? share : 1.0F;
    const auto whole = length > 0.0F ? length : static_cast<float>(pixels) / shown;
    const auto step = whole * shown / static_cast<float>(samples);
    return {.whole = whole, .start = whole * from + 0.5F * step, .step = step};
}

auto grid_of(const imaging_field_picture& picture, const scheduling_request& request, const scheduling_resource& mip) -> field_grid {
    const auto across = side(picture.canvas.extent.x, picture.window.x, picture.window.z, request.width, mip.extent[0]);
    const auto down = side(picture.canvas.extent.y, picture.window.y, picture.window.w, request.height, mip.extent[1]);
    const auto repeat = [](shading_texture_wrap wrap, float whole) static { return wrap == shading_texture_wrap_periodic ? whole : 0.0F; };
    return {
        .origin = {.x = across.start, .y = down.start},
        .across = {.x = across.step},
        .down = {.y = down.step},
        .inward = {},
        .extent = {across.whole, down.whole},
        .corner = {},
        .right = {.x = repeat(picture.across, across.whole)},
        .below = {.y = repeat(picture.down, down.whole)},
        .stretch = 1.0F,
        .time = picture.canvas.time,
        .shutter = picture.canvas.shutter,
        .block = 0U
    };
}

auto planned(const imaging_field_picture& picture, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto chain = scheduling::chain_of(picture.fields);
    return every(within_limits(picture, picture.canvas.shutter, picture.levels),
        within("window.left", picture.window.x, 0.0, 1.0),
        within("window.top", picture.window.y, 0.0, 1.0),
        within("window.width", picture.window.z, 0.0, 1.0),
        within("window.height", picture.window.w, 0.0, 1.0),
        within("fields.pictures", chain.pictures, 0.0, std::numeric_limits<std::uint64_t>::digits - imaging_field_role_followed))
        .transform([&] {
            Plan plan{request, imaging_field_role_picture};
            auto content = plan.picture(scheduling_format_any);
            content.levels = picture.levels;
            const auto drawn = plan.result(imaging_field_role_picture, content);
            const auto handles = chain.handles(plan, imaging_field_role_followed, 0U);
            const field_output output{.texture = 0U, .holds = picture.holds, .lane = picture.lane};
            std::ranges::for_each(std::views::indices(std::max(content.levels, 1U)), [&](std::uint32_t level) {
                const auto mip = level_of(content, level);
                const scheduling_argument target{
                    .kind = scheduling_argument_kind_handle, .slot = 2U, .resource = std::to_underlying(drawn), .access = scheduling_access_written, .level = picture.levels > 1U ? level + 1U : 0U
                };
                plan.add({.function = "shading_fields_plane", .grid = {mip.extent[0], mip.extent[1], 1U}, .cut = scheduling_axis_flags_all},
                    {target},
                    {.records = {Record{chain.bytes}, Record{grid_of(picture, request, mip)}, Record{output}}, .constants = {chain.kinds}, .handles = handles});
            });
            return plan;
        });
}

}

extern "C" auto imaging_field_plan(const imaging_field_picture* picture, const scheduling_request* request, void* _Nullable storage, std::size_t size, scheduling_refusal* _Nullable refusal) noexcept
    -> std::size_t {
    return scheduling::stated([&] { return planned(*picture, *request); }, storage, size, refusal);
}

}

#pragma clang assume_nonnull end
