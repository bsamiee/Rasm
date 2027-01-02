#include "fields.h"

#include <algorithm>
#include <array>
#include <cstdint>
#include <expected>
#include <ranges>
#include <utility>

#include "data/parameters/vectors.h"
#include "graphics/imaging/filters/downsampling.hxx"
#include "graphics/imaging/records.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/noise.h"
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

auto noise_variants(const scheduling::Field_view& fields) -> scheduling_constant {
    const Steps<field_steps_limit> steps{fields.bytes.subspan(std::min(fields.bytes.size(), sizeof(fields.header))), fields.header.steps};
    const auto variants = [](const field_noise& noise) static {
        const std::array axes{noise.wavelength.x, noise.wavelength.y, noise.wavelength.z, noise.evolution};
        const auto rank = std::max(1U, static_cast<std::uint32_t>(std::ranges::count_if(axes, [](float axis) static { return axis > 0.0F; })));
        return std::ranges::fold_left(std::views::iota(1U, rank + 1U), 0U, [&](std::uint32_t held, std::uint32_t axis) { return held | field_noise_bit(noise.basis, axis); });
    };
    const auto include = [&](std::uint32_t mask, std::uint32_t index) {
        const auto bytes = steps[index];
        const auto step = loaded<field_step>(bytes);
        return step.type != field_kind_noise ? mask : step.own != 0U ? ~0U : mask | variants(loaded<field_noise>(bytes.subspan(sizeof(step) + step.followers * sizeof(field_follower))));
    };
    return scheduling::constant(field_noise_constant, std::ranges::fold_left(std::views::indices(fields.header.steps), 0U, include));
}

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
    return every(scheduling::sized(request),
        within_limits(picture, picture.canvas.shutter, picture.levels),
        within("window.left", picture.window.x, 0.0, 1.0),
        within("window.top", picture.window.y, 0.0, 1.0),
        within("window.width", picture.window.z, 0.0, 1.0),
        within("window.height", picture.window.w, 0.0, 1.0),
        fields.fits(imaging_field_role_followed, "fields.pictures"))
        .transform([&] {
            Plan plan{request, imaging_field_role_picture};
            auto content = plan.picture();
            content.levels = picture.levels;
            const auto drawn = plan.result(imaging_field_role_picture, content);
            const auto handles = fields.handles(plan, imaging_field_role_followed, 0U);
            const Record chain{fields};
            const auto kinds = fields.kinds();
            const auto noise = noise_variants(fields);
            const field_output output{.texture = 0U, .holds = picture.holds, .lane = picture.lane};
            std::ranges::for_each(std::views::indices(std::max(content.levels, 1U)), [&](std::uint32_t level) {
                const auto mip = level_of(content, level);
                const scheduling_argument target{
                    .kind = scheduling_argument_kind_handle, .slot = 2U, .resource = std::to_underlying(drawn), .access = scheduling_access_written, .level = picture.levels > 1U ? level + 1U : 0U
                };
                plan.add(Plan::spread_over({.function = "shading_fields_plane"}, mip),
                    {target},
                    {.records = {chain, Record{grid_of(picture, request, mip)}, Record{output}}, .constants = {kinds, noise}, .handles = handles});
            });
            return plan;
        });
}

}

SCHEDULING_PLAN(imaging_field, imaging_field_picture, picture)

}

#pragma clang assume_nonnull end
