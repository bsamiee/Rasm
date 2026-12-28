#pragma once

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <iterator>
#include <span>
#include <utility>
#include <vector>

#include "graphics/imaging/analysis/stripes.hpp"
#include "graphics/scheduling/plan.hpp"
#include "hatching.h"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

// --- [TYPES] ---------------------------------------------------------------------------

struct Hatched_picture {
    scheduling::Resource picture;
    scheduling::Resource form;
    scheduling::Resource relief;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto hatched(scheduling::Plan& plan, Hatching record, std::span<const Hatch_layer> layers, const Hatched_picture& read, const scheduling_resource& finished) -> scheduling::Resource {
    record.layers = static_cast<std::uint32_t>(layers.size());
    const auto rows = [&](const Hatch_layer& layer) {
        const Stripes stated{
            .spacing = layer.spacing,
            .pitch = layer.pitch,
            .stagger = layer.stagger,
            .angle = layer.angle,
            .hand = record.hand,
            .following = record.following,
            .crowding = layer.crowding,
            .middle = 0.5F,
            .reach = 4.0F,
            .tone = {-record.luminance.x, -record.luminance.y, -record.luminance.z, 0.0F},
            .ground = 1.0F,
            .level = 0U
        };
        const auto crowded = layer.crowding.x != 0.0F || layer.crowding.y != 0.0F;
        const auto grid = Stripe_grid::over(finished.extent[0], finished.extent[1], layer.spacing);
        return record.following > 0.0F || crowded ? stripes(plan, stated, grid, read.form, crowded ? read.picture : scheduling::Resource::none) : Solved_stripes{};
    };
    std::vector<Solved_stripes> solved{};
    std::ranges::transform(layers, std::back_inserter(solved), rows);
    solved.resize(hatch_most_layers);
    std::vector<scheduling::Resource> textures{read.picture, read.relief};
    std::ranges::transform(solved, std::back_inserter(textures), &Solved_stripes::stripes);
    std::ranges::transform(solved, std::back_inserter(textures), &Solved_stripes::waves);
    return plan.run({.function = "imaging_hatching"}, finished, {.resources = std::move(textures), .records = {scheduling::Record{record}, scheduling::Record{layers}}});
}

}

#pragma clang assume_nonnull end
