#pragma once

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <iterator>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#include "graphics/imaging/analysis/stripes.hpp"
#include "graphics/scheduling/plan.hpp"
#include "hatching.h"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

// --- [TYPES] ---------------------------------------------------------------------------

struct Hatched_ground {
    scheduling::Resource form{};
    scheduling::Resource area{};
};

struct Hatched_picture {
    scheduling::Resource picture;
    scheduling::Resource form;
    scheduling::Resource relief;
    Stripe_frame frame{};
    float slack{0.5F};
    float interval{};
    std::span<const Hatched_ground> grounds{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto hatched(scheduling::Plan& plan, Hatching record, std::span<const Hatch_layer> layers, const Hatched_picture& read, const scheduling_resource& finished) -> scheduling::Resource {
    record.layers = static_cast<std::uint32_t>(layers.size());
    const auto rows = [&](std::uint32_t index, const Hatch_layer& layer) {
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
            .slack = read.slack,
            .interval = read.interval,
            .level = 0U
        };
        const auto ground = index < read.grounds.size() ? read.grounds[index] : Hatched_ground{};
        const auto directions = ground.form != scheduling::Resource::none ? ground.form : read.form;
        const auto crowded = layer.crowding.x != 0.0F || layer.crowding.y != 0.0F;
        auto frame = read.frame;
        frame.pairs = frame.pairs.transform([&](const Stripe_pairs& first) { return Stripe_pairs{.stripes = first.stripes + 2U * index, .waves = first.waves + 2U * index}; });
        return record.following > 0.0F || crowded
                   ? stripes(plan, stated, Stripe_grid::over(finished.extent[0], finished.extent[1], stated), directions, crowded ? read.picture : scheduling::Resource::none, frame)
                   : Solved_stripes{};
    };
    std::vector<Solved_stripes> solved{};
    std::ranges::for_each(std::views::enumerate(layers), [&](const auto& row) { solved.push_back(rows(static_cast<std::uint32_t>(std::get<0>(row)), std::get<1>(row))); });
    solved.resize(hatch_most_layers);
    std::vector<scheduling::Resource> textures{read.picture, read.relief};
    std::ranges::transform(solved, std::back_inserter(textures), &Solved_stripes::stripes);
    std::ranges::transform(solved, std::back_inserter(textures), &Solved_stripes::waves);
    textures.push_back(read.frame.outlines);
    std::ranges::transform(read.grounds | std::views::take(static_cast<std::ptrdiff_t>(layers.size())), std::back_inserter(textures), &Hatched_ground::area);
    textures.resize(3U + (3U * std::size_t{hatch_most_layers}), scheduling::Resource::none);
    return plan.run({.function = "imaging_hatching"}, finished, {.resources = std::move(textures), .records = {scheduling::Record{record}, scheduling::Record{layers}}});
}

}

#pragma clang assume_nonnull end
