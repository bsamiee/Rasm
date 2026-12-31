#pragma once

#include "data/parameters/parameter.h"
#include "graphics/shading/primitives.h"

#include "structure_tensor.h"

#ifndef __METAL_VERSION__
#include <cstdint>
#include <optional>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#endif

// --- [VALUES] --------------------------------------------------------------------------

CONSTANT uint32_t structure_constant_source = 0U;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Structure_source : uint8_t {
    picture MEANING("Directions along which a picture or a normal map changes least"),
    positions MEANING("Directions along which a surface bends least, from its positions with coverage in alpha"),
    vectors MEANING("Directions of the vectors in red and green, as long as they are strong: drawn strokes, a velocity, a slope")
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

// --- [OPERATIONS] ----------------------------------------------------------------------

auto form(scheduling::Plan& plan,
    scheduling::Resource picture,
    const scheduling_resource& content,
    const imaging_structure& structure,
    scheduling::Resource outlines = scheduling::Resource::none,
    std::optional<std::uint32_t> guides = {}) -> scheduling::Resource;

inline auto form(scheduling::Plan& plan, scheduling::Resource picture, const scheduling_resource& content, float deviation) -> scheduling::Resource {
    return form(plan, picture, content, imaging_structure{.deviation = deviation, .faint = imaging_structure_faint});
}

}

#pragma clang assume_nonnull end
#endif
