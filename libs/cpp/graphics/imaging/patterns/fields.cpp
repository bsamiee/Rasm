#include "fields.h"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>
#include <utility>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/fields/preparation.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

namespace {

using scheduling::every;
using scheduling::greatest_finite;
using scheduling::Plan;
using scheduling::Record;
using scheduling::within;

// --- [TYPES] ---------------------------------------------------------------------------

struct Side {
    float whole;
    float start;
    float step;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto texels(std::uint32_t pixels, std::uint32_t level) -> std::uint32_t { return std::max(pixels >> level, 1U); }

auto side(float length, float from, float share, std::uint32_t pixels, std::uint32_t level) -> Side {
    const auto shown = share > 0.0F ? share : 1.0F;
    const auto whole = length > 0.0F ? length : static_cast<float>(pixels) / shown;
    const auto step = whole * shown / static_cast<float>(texels(pixels, level));
    return {.whole = whole, .start = whole * from + 0.5F * step, .step = step};
}

auto grid_of(const imaging_field_picture& picture, const scheduling_request& request, std::uint32_t level) -> field_grid {
    const auto across = side(picture.canvas.extent.x, picture.window.x, picture.window.z, request.width, level);
    const auto down = side(picture.canvas.extent.y, picture.window.y, picture.window.w, request.height, level);
    const auto repeat = [](metal_wrap_mode_code wrap, float whole) static { return wrap == metal_wrap_mode_code_periodic ? whole : 0.0F; };
    return {
        .origin = {across.start, down.start, 0.0F},
        .across = {across.step, 0.0F, 0.0F},
        .down = {0.0F, down.step, 0.0F},
        .inward = {},
        .extent = {across.whole, down.whole},
        .right = {repeat(picture.across, across.whole), 0.0F, 0.0F},
        .below = {0.0F, repeat(picture.down, down.whole), 0.0F},
        .stretch = 1.0F,
        .time = picture.canvas.time,
        .shutter = picture.canvas.shutter,
        .block = 0U
    };
}

auto planned(const imaging_field_picture& picture, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto roles = 64U;
    constexpr auto most_levels = 15U;
    const auto chain = scheduling::Field_chain::of(picture.fields);
    return every(within("canvas.shutter", picture.canvas.shutter, 0.0, greatest_finite),
        within("window.left", picture.window.x, 0.0, 1.0),
        within("window.top", picture.window.y, 0.0, 1.0),
        within("window.width", picture.window.z, 0.0, 1.0),
        within("window.height", picture.window.w, 0.0, 1.0),
        within("levels", picture.levels, 0.0, most_levels),
        within("fields.pictures", chain.pictures, 0.0, roles - imaging_field_role_followed))
        .transform([&] {
            Plan plan{request, imaging_field_role_picture};
            auto content = plan.picture(scheduling_format_any);
            content.levels = picture.levels;
            const auto drawn = plan.result(imaging_field_role_picture, content);
            const auto handles = chain.handles(plan, imaging_field_role_followed, 0U);
            std::ranges::for_each(std::views::indices(std::max(picture.levels, 1U)), [&](std::uint32_t level) {
                const field_output output{.texture = 0U, .holds = picture.holds, .lane = picture.lane};
                const scheduling_argument target{
                    .kind = scheduling_argument_kind_handle, .slot = 2U, .resource = std::to_underlying(drawn), .access = scheduling_access_written, .level = picture.levels > 1U ? level + 1U : 0U
                };
                plan.add({.function = "shading_fields_plane", .grid = {texels(request.width, level), texels(request.height, level), 1U}, .cut = scheduling_axis_flags_all},
                    {target},
                    {.records = {Record{chain.bytes}, Record{grid_of(picture, request, level)}, Record{output}}, .handles = handles});
            });
            return plan;
        });
}

}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

extern "C" auto imaging_field_plan(const imaging_field_picture* picture, const scheduling_request* request, void* _Nullable storage, std::size_t size, scheduling_refusal* _Nullable refusal) noexcept
    -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*picture, *request); }, storage, size, refusal);
}

#pragma clang assume_nonnull end
