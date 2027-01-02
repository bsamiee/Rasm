#include "structure_tensor.h"

#include <algorithm>
#include <array>
#include <cstdint>
#include <expected>
#include <optional>
#include <ranges>
#include <utility>

#include "graphics/imaging/filters/downsampling.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"

#include "structure_tensor.hxx"

namespace graphics::imaging {

namespace {

using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const imaging_structure& structure, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return scheduling::every(scheduling::sized(request), within_limits(structure, structure.deviation, structure.faint)).transform([&] {
        Plan plan{request, imaging_structure_role_form};
        const auto guides = request.held & scheduling::role_mask(imaging_structure_role_strokes, imaging_structure_role_positions, imaging_structure_role_normals);
        const auto picture = guides != 0U ? plan.supplied(imaging_structure_role_picture) : plan.required(imaging_structure_role_picture, plan.picture());
        plan.deliver(
            imaging_structure_role_form, form(plan, picture, plan.picture(scheduling_format_rgba16_float), structure, plan.supplied(imaging_structure_role_outlines), imaging_structure_role_strokes));
        return plan;
    });
}

}

auto form(Plan& plan, Resource picture, const scheduling_resource& content, const imaging_structure& structure, Resource outlines, std::optional<std::uint32_t> guides) -> Resource {
    const auto& [width, height, _] = content.extent;
    const auto levels = halvings(plane(content.format, width, height));
    const auto supplied = [&](imaging_guide guide) { return guides ? plan.supplied(*guides + guide, plane(scheduling_format_any, width, height)) : Resource::none; };
    const std::array sources{
        std::pair{supplied(imaging_guide_strokes), Structure_source::vectors},
        std::pair{supplied(imaging_guide_positions), Structure_source::positions},
        std::pair{supplied(imaging_guide_normals), Structure_source::picture},
        std::pair{picture, Structure_source::picture}
    };
    auto shown = sources | std::views::filter([](const auto& source) static { return source.first != Resource::none; });
    const auto stated = [&](std::uint32_t level) { return Record{Structure_level{.structure = structure, .level = level, .width = width, .height = height}}; };
    const auto gather = [&](std::uint32_t level, Resource finer) {
        return plan.run({.function = "imaging_structure_gather"}, levels[level], {.resources = {finer, outlines}, .records = {stated(level)}});
    };
    return std::ranges::fold_left(shown | std::views::reverse, Resource::none, [&](Resource under, const auto& source) {
        const auto& [image, kind] = source;
        const auto first = plan.run({.function = "imaging_structure_tensor"}, levels.front(), {.resources = {image, outlines}, .constants = {scheduling::constant(structure_constant_source, kind)}});
        const auto join = [&](std::uint32_t level, Resource fine, Resource coarse) {
            const auto output = level == 0U && &source == &shown.front() ? content : levels[level];
            return plan.run({.function = "imaging_structure_spread"}, output, {.resources = {fine, coarse, outlines, level == 0U ? under : Resource::none}, .records = {stated(level)}});
        };
        return spread_levels(first, static_cast<std::uint32_t>(levels.size()), gather, join);
    });
}

SCHEDULING_PLAN(imaging_structure, imaging_structure, structure)

}
