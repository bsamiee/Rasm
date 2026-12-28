#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "structure_tensor.h"
#ifndef __METAL_VERSION__
#include <algorithm>
#include <bit>
#include <cstdint>
#include <initializer_list>
#include <ranges>
#include <utility>
#include <vector>

#include "graphics/scheduling/plan.hpp"
#endif

// --- [VALUES] --------------------------------------------------------------------------

CONSTANT uint32_t structure_constant_source = 0U;

// --- [TYPES] ---------------------------------------------------------------------------

enum Structure_source : uint32_t {
    structure_source_picture MEANING("Directions along which a picture or a normal map changes least"),
    structure_source_positions MEANING("Directions along which a surface bends least, from its positions with coverage in alpha"),
    structure_source_vectors MEANING("Directions of the vectors in red and green, as long as they are strong: drawn strokes, a velocity, a slope")
};

struct Structure_level {
    imaging_structure structure;
    uint32_t level MEANING("Halvings of the picture the written level has");
    uint32_t width MEANING("Pixels of the picture itself");
    uint32_t height;
};

static_assert(sizeof(Structure_level) == 20U && alignof(Structure_level) == 4U);

#ifndef __METAL_VERSION__
#pragma clang assume_nonnull begin

namespace graphics::imaging {

// --- [TYPES] ---------------------------------------------------------------------------

struct Form_guide {
    scheduling::Resource picture;
    Structure_source source{structure_source_picture};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto form(scheduling::Plan& plan,
    std::initializer_list<Form_guide> guides,
    const scheduling_resource& content,
    const imaging_structure& structure,
    scheduling::Resource outlines = scheduling::Resource::none) -> scheduling::Resource {
    const auto levels = std::views::indices(static_cast<std::uint32_t>(std::bit_width(std::max({content.extent[0], content.extent[1], 1U}) - 1U)));
    const auto leveled = [&](std::uint32_t level) {
        const auto side = [&](std::uint32_t whole) { return (whole + (1U << level) - 1U) >> level; };
        return scheduling::plane(content.format, side(content.extent[0]), side(content.extent[1]));
    };
    const auto staged = [&](const char* function, std::uint32_t level, const scheduling_resource& output, std::vector<scheduling::Resource> read) {
        const Structure_level record{.structure = structure, .level = level, .width = content.extent[0], .height = content.extent[1]};
        return plan.run({.function = function}, output, {.resources = std::move(read), .records = {scheduling::Record{record}}});
    };
    const auto shown = [](const Form_guide& guide) static { return guide.picture != scheduling::Resource::none; };
    const auto* const leading = std::ranges::find_if(guides, shown);
    return std::ranges::fold_left(guides | std::views::filter(shown) | std::views::reverse, scheduling::Resource::none, [&](scheduling::Resource under, const Form_guide& guide) {
        std::vector gathered{plan.run(
            {.function = "imaging_structure_tensor"}, leveled(0U), {.resources = {guide.picture, outlines}, .constants = {scheduling::constant(structure_constant_source, guide.source)}})};
        std::ranges::for_each(levels, [&](std::uint32_t level) { gathered.push_back(staged("imaging_structure_gather", level + 1U, leveled(level + 1U), {gathered.back(), outlines})); });
        return std::ranges::fold_left(
            std::views::indices(static_cast<std::uint32_t>(gathered.size())) | std::views::reverse, scheduling::Resource::none, [&](scheduling::Resource above, std::uint32_t level) {
                const auto ends = level == 0U;
                return staged("imaging_structure_spread", level, ends && &guide == leading ? content : leveled(level), {gathered[level], above, outlines, ends ? under : scheduling::Resource::none});
            });
    });
}

inline auto form(scheduling::Plan& plan, std::initializer_list<Form_guide> guides, const scheduling_resource& content, float deviation) -> scheduling::Resource {
    return form(plan, guides, content, imaging_structure{.deviation = deviation, .faint = imaging_structure_faint});
}

inline auto guided(scheduling::Plan& plan, std::uint32_t guides, scheduling::Resource picture, const scheduling_resource& content, const imaging_structure& structure, scheduling::Resource outlines)
    -> scheduling::Resource {
    const auto supplied = [&](imaging_guide guide) { return plan.supplied(guides + guide, scheduling::plane(scheduling_format_any, content.extent[0], content.extent[1])); };
    return form(plan,
        {{.picture = supplied(imaging_guide_strokes), .source = structure_source_vectors},
            {.picture = supplied(imaging_guide_positions), .source = structure_source_positions},
            {.picture = supplied(imaging_guide_normals)},
            {.picture = picture}},
        content,
        structure,
        outlines);
}

}

#pragma clang assume_nonnull end
#endif
