#pragma once

#include <cstdint>
#include <expected>
#include <span>
#include <vector>

#include "air.h"
#include "clouds.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

namespace graphics::effects {

// --- [TYPES] ---------------------------------------------------------------------------

struct Cloud_roles {
    std::uint32_t picture;
    std::uint32_t moments;
    std::uint32_t shades;
    std::uint32_t droplets;
    std::uint32_t crystals;

    static constexpr auto from(std::uint32_t first) -> Cloud_roles {
        return {
            .picture = first,
            .moments = first + 1U,
            .shades = first + 2U,
            .droplets = first + 2U + effect_cloud_most_shades,
            .crystals = first + 2U + effect_cloud_most_shades + effect_cloud_most_decks
        };
    }
};

struct Cloud_sky {
    effect_cloud_drawing clouds;
    effect_cloud_frame frame;
    effect_sky_medium medium;
    effect_sky_sight sight;

    auto decks() const -> std::span<const effect_cloud_deck> { return scheduling::listed(clouds.decks, clouds.march.decks); }
};

struct Cloud_air {
    scheduling::Resource depths;
    scheduling::Resource scattering;
    scheduling::Resource surfaces;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto drawable(const Cloud_sky& sky) -> std::expected<void, scheduling_refusal>;

auto shaded(scheduling::Plan& plan, const Cloud_sky& sky, const Cloud_roles& roles) -> std::vector<scheduling::Resource>;

auto drawn(scheduling::Plan& plan, const Cloud_sky& sky, const Cloud_roles& roles, std::uint32_t pair, const Cloud_air& air, const scheduling_request& request) -> scheduling::Resource;

}
