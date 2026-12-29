#include "glitch.h"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>

#include "data/outcomes/borrowed.hxx"
#include "graphics/imaging/motion.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/fields/visits.hxx"

namespace graphics::imaging {

namespace {

using scheduling::any_size;
using scheduling::chain_of;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::Plan;
using scheduling::Record;
using scheduling::Resource;
using scheduling::texture;
using scheduling::within;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto fitted(const imaging_glitch_settings& glitch, std::uint32_t width, std::uint32_t height) -> std::expected<void, scheduling_refusal> {
    const auto& blocks = glitch.blocks;
    const auto pixel = 1.0F / (std::min(glitch.aspect, 1.0F) * static_cast<float>(std::min(width, height)));
    const auto walked = [&] {
        const auto reach = [pixel](const graphics::shading::Element_seen& block) { return graphics::shading::Element_reach{.radius = block.size + (0.5F * pixel), .swept = 0.0F}; };
        return every(within("blocks.layers", blocks.layers, 0.0, graphics::shading::most_layers(blocks)),
            within("blocks.spacing", blocks.spacing, graphics::shading::least_spacing(blocks, reach), greatest_finite));
    };
    return glitch.layout == imaging_glitch_layout_scattered && imaging_glitch_breaks(glitch) ? walked() : std::expected<void, scheduling_refusal>{};
}

auto accepted(const imaging_glitch& asked, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    constexpr double most_pictures = std::numeric_limits<std::uint64_t>::digits - imaging_glitch_role_followed;
    const auto& glitch = asked.glitch;
    return every(scheduling::sized(request),
        motion_span(glitch.motion, scheduling::includes(request.held, imaging_glitch_role_motion)),
        within("fields", chain_of(asked.fields).pictures, 0.0, most_pictures),
        within_limits(glitch, glitch.aspect, glitch.blocks.levels, glitch.stops, glitch.smear))
        .and_then([&] { return fitted(glitch, request.width, request.height); });
}

auto planned(const imaging_glitch& asked, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return accepted(asked, request).transform([&] {
        Plan plan{request, imaging_glitch_role_torn};
        const auto any = plan.picture(scheduling_format_any);
        const auto wanted = [&](imaging_glitch_role role, const scheduling_resource& content) { return plan.wants(role) ? plan.result(role, content) : Resource::none; };
        const auto chain = chain_of(asked.fields);
        plan.add({.function = "imaging_glitch", .grid = {request.width, request.height, 1U}, .cut = scheduling_axis_flags_all},
            {texture(0U, wanted(imaging_glitch_role_torn, any), scheduling_access_written),
                texture(1U, plan.required(imaging_glitch_role_picture, any)),
                texture(2U, plan.supplied(imaging_glitch_role_motion, any_size(any))),
                texture(3U, wanted(imaging_glitch_role_moves, plan.picture(scheduling_format_rgba32_float)), scheduling_access_written)},
            {.records = {Record{asked.glitch}, Record{chain.bytes}, Record{asked.pixels}}, .constants = {chain.form, chain.kinds}, .handles = chain.handles(plan, imaging_glitch_role_followed, 1U)});
        return plan;
    });
}

}

// --- [PLANS]

extern "C" auto imaging_glitch_plan(const imaging_glitch* glitch, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*glitch, *request); }, storage, size, refusal);
}

extern "C" auto imaging_glitch_fits(const imaging_glitch_settings* glitch, std::uint32_t width, std::uint32_t height, scheduling_refusal* refusal) noexcept -> bool {
    return scheduling::answered(scheduling::sized({.width = width, .height = height}).and_then([&] { return fitted(*glitch, width, height); }), data::outcomes::borrowed(refusal));
}

}
