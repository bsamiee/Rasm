#pragma once

#include <Metal/Metal.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <initializer_list>
#include <iterator>
#include <memory>
#include <ranges>
#include <span>
#include <string_view>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "domain.h"
#include "followed_rows.hpp"
#include "graphics/scheduling/outcome.hpp"
#include "graphics/scheduling/queue.hpp"
#include "graphics/shading/fields/pictures.h"
#include "walls.hpp"
#include "world.hpp"

#pragma clang assume_nonnull begin

namespace graphics::simulation {

// --- [TYPES] ---------------------------------------------------------------------------

struct Standing {
    id<MTLTexture> _Nullable faces{};
    std::shared_ptr<const Lease> lease{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FIELDS]

inline auto field_of(id<MTLTexture> texture, const simulation_domain& domain, std::uint32_t slot, double time) -> field_picture {
    const std::array cells{static_cast<std::uint32_t>(texture.width), static_cast<std::uint32_t>(texture.height), static_cast<std::uint32_t>(texture.depth)};
    auto volume = simulation_domain_field(&domain, cells.data());
    volume.picture.texture = (__bridge void*)texture;
    volume.picture.slot = slot;
    volume.time = static_cast<float>(time);
    return volume;
}

// --- [SCENE]

inline auto named(std::span<void* const> textures, std::string_view member) -> std::vector<Named> {
    return textures | std::views::transform([member](void* texture) { return Named{.allocation = (__bridge id<MTLTexture>)texture, .member = member}; }) | std::ranges::to<std::vector>();
}

inline auto bound_after(std::size_t roles, std::span<const field_picture_slot> pictures) -> std::vector<scheduling::Bound> {
    std::vector<scheduling::Bound> resources(roles + pictures.size());
    std::ranges::transform(pictures, std::next(resources.begin(), static_cast<std::ptrdiff_t>(roles)), [](const field_picture_slot& slot) static {
        return scheduling::Bound{.resource = (__bridge id<MTLTexture>)slot.texture};
    });
    return resources;
}

struct Bodies {
    std::vector<simulation_body> held{};
    std::shared_ptr<const Kept_fields> follows{};
    std::size_t list{};
    bool moving{};

    template <typename Stated>
    static auto of(const Stated& scene) -> std::expected<Bodies, scheduling::Failure> {
        const auto counted = scheduling::valid({{.holds = scene.body_count <= simulation_most_bodies, .reason = std::format("a scene takes at most {} bodies", +simulation_most_bodies)}});
        return counted.and_then([&] { return Kept_fields::of(scene.follows); }).and_then([&](std::shared_ptr<const Kept_fields> follows) {
            Bodies made{.held = data::outcomes::borrowed(scene.bodies, scene.body_count) | std::ranges::to<std::vector>(), .follows = std::move(follows), .list = offsetof(Stated, bodies) + 1U};
            const auto accepted = [&](Rows rows) {
                made.moving = rows.moving;
                return Planner<Body_cells, faces_plan>::accepted({.bodies = std::move(rows)}, {.wanted = 1U});
            };
            return made.rows({}).and_then(accepted).transform([&] { return std::move(made); });
        });
    }

    auto rows(Field_moment moment) const -> std::expected<Rows, scheduling::Failure> {
        return followed(Rows{}, follows->stated(), list, std::span{held}, moment).transform_error([](const field_lowered& lowered) static {
            return scheduling::refused(refusal_of("follows.fields", lowered)).error();
        });
    }

    auto needs(std::initializer_list<Named> pictures, bool passing) const -> Needs {
        Needs made{.named = named(follows->textures(), "follows"), .passing = passing};
        made.named.append_range(pictures | std::views::filter([](const Named& picture) static { return picture.allocation != nil; }));
        return made;
    }
};

// --- [PASSES]

inline auto stood(
    Step& step, const simulation_domain& domain, const Bodies& bodies, const std::array<std::uint32_t, 3>& cells, const Standing& before, std::vector<std::shared_ptr<const Lease>>& leases)
    -> std::expected<Standing, scheduling::Failure> {
    const Field_moment moment{.time = step.moment.start(), .interval = step.moment.interval};
    const auto placed = [&](Rows rows) {
        const Body_cells standing{.domain = domain, .cells = cells, .moment = moment, .bodies = std::move(rows)};
        auto resources = bound_after(1UZ, pictures_in(standing.bodies));
        return step.run(Planner<Body_cells, faces_plan>::operation(standing, resources, 1U)).transform([&](const std::shared_ptr<const Lease>& lease) {
            leases.push_back(lease);
            return Standing{.faces = static_cast<id<MTLTexture>>(resources.front().resource), .lease = lease};
        });
    };
    const bool stays = !step.begins && !bodies.moving;
    return !stays && !bodies.held.empty() ? bodies.rows(moment).and_then(placed) : std::expected<Standing, scheduling::Failure>{stays ? before : Standing{}};
}

}

#pragma clang assume_nonnull end
