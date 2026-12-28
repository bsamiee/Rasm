#pragma once

#import <Metal/Metal.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "data/outcomes/traversal.hpp"
#include "domain.h"
#include "followed_rows.hpp"
#include "graphics/scheduling/outcome.hpp"
#include "graphics/scheduling/queue.hpp"
#include "graphics/scheduling/transients.hpp"
#include "graphics/shading/fields/pictures.h"
#include "library.hpp"
#include "world.hpp"

#pragma clang assume_nonnull begin

namespace graphics::simulation {

// --- [TYPES] ---------------------------------------------------------------------------

struct Bound_rows {
    std::vector<std::byte> bytes{};
    std::vector<id<MTLAllocation>> reached{};
    std::uint32_t count{};
    bool follows{};
    bool moving{};
};

struct Standing {
    id<MTLTexture> _Nullable faces{};
    std::shared_ptr<const Lease> lease{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GRIDS]

constexpr auto dimensions(const simulation_domain& domain) -> std::array<float, 3> { return {domain.size.x, domain.size.y, domain.size.z}; }

inline auto bounded(const simulation_domain& domain) -> scheduling::Rule {
    const auto paired = [](const auto& ends) static {
        const auto& [lower, upper] = ends;
        return std::max(lower, upper) <= simulation_side_periodic && (lower == simulation_side_periodic) == (upper == simulation_side_periodic);
    };
    return {
        .holds = std::ranges::all_of(dimensions(domain), [](float length) static { return length > 0.0F && std::isfinite(length); })
                 && std::ranges::all_of(std::views::zip(std::span{domain.lower}, std::span{domain.upper}), paired),
        .reason = "a domain is longer than zero on every axis, and an axis is periodic at both ends or at none"
    };
}

inline auto resolved(const simulation_domain& domain, float cell) -> MTLSize {
    std::array<std::uint32_t, 3> cells{};
    simulation_domain_cells_read(&domain, cell, cells.data());
    return {.width = cells[0], .height = cells[1], .depth = cells[2]};
}

// --- [MEMORY]

constexpr auto volume(MTLPixelFormat format, MTLSize cells) -> scheduling::Shape { return {.format = format, .extent = cells, .type = MTLTextureType3D}; }

inline auto allocatable(MTLSize cells) -> std::expected<MTLSize, scheduling::Failure> {
    return scheduling::valid(
        {{.holds = std::max({cells.width, cells.height, cells.depth}) <= simulation_most_side, .reason = std::format("a grid takes at most {} cells along an axis", +simulation_most_side)}})
        .transform([&] { return cells; });
}

// --- [FIELDS]

inline auto field_of(id<MTLTexture> texture, const simulation_domain& domain, std::uint32_t slot, double time) -> field_picture {
    const std::array cells{static_cast<std::uint32_t>(texture.width), static_cast<std::uint32_t>(texture.height), static_cast<std::uint32_t>(texture.depth)};
    auto volume = simulation_domain_field(&domain, cells.data());
    volume.picture.texture = (__bridge void*)texture;
    volume.picture.slot = slot;
    volume.time = static_cast<float>(time);
    return volume;
}

// --- [ROWS]

inline auto bound(Rows rows) -> Bound_rows {
    std::vector<id<MTLAllocation>> reached;
    std::ranges::for_each(rows.pictures, [&](const Rows::Picture& picture) {
        const auto texture = (__bridge id<MTLTexture>)picture.slot.texture;
        const auto handle = std::bit_cast<std::array<std::byte, sizeof(MTLResourceID)>>(texture.gpuResourceID);
        std::ranges::copy(handle, std::span{rows.bytes}.subspan(picture.offset).begin());
        reached.push_back(texture);
    });
    return {.bytes = std::move(rows.bytes), .reached = std::move(reached), .count = rows.count, .follows = rows.follows, .moving = rows.moving};
}

inline auto named(const Kept_fields& follows) -> std::vector<id<MTLAllocation>> {
    return follows.textures() | std::views::transform([](void* texture) static -> id<MTLAllocation> { return (__bridge id<MTLTexture>)texture; }) | std::ranges::to<std::vector>();
}

struct Bodies {
    std::vector<simulation_body> held{};
    std::shared_ptr<const Kept_fields> follows{};
    std::size_t list{};
    bool moving{};

    static auto of(std::span<const simulation_body> stated, std::shared_ptr<const Kept_fields> follows, std::size_t list) -> std::expected<Bodies, scheduling::Failure> {
        Bodies made{.held = stated | std::ranges::to<std::vector>(), .follows = std::move(follows), .list = list};
        return scheduling::valid({{.holds = stated.size() <= simulation_most_bodies, .reason = std::format("a scene takes at most {} bodies", +simulation_most_bodies)}})
            .and_then([&] { return made.rows({}); })
            .transform([&](const Bound_rows& rows) {
                made.moving = rows.moving;
                return std::move(made);
            });
    }

    auto rows(Field_moment moment) const -> std::expected<Bound_rows, scheduling::Failure> {
        return followed(Rows{}, follows->stated(), list, std::span{held}, moment).transform_error(refusal_of).transform(bound);
    }
};

// --- [PASSES]

inline auto stood(Step& step, const simulation_domain& domain, const Bodies& bodies, MTLSize cells, const Standing& before, std::vector<std::shared_ptr<const Lease>>& leases)
    -> std::expected<Standing, scheduling::Failure> {
    const auto placed = [&] {
        const Field_moment moment{.time = step.moment.start(), .interval = step.moment.interval};
        Fresh fresh{step.pool};
        const auto faces = fresh.image(volume(MTLPixelFormatRGBA16Float, cells));
        const auto walled = [&](Bound_rows rows) {
            const simulation_standing standing{.domain = domain, .bodies = rows.count, .time = static_cast<float>(moment.time), .interval = static_cast<float>(moment.interval)};
            return step.schedule.run(scheduling::Pass{
                .kernel = {.name = "simulation_walls", .constants = {{.index = simulation_constant_followed, .value = rows.follows ? 1U : 0U}}},
                .grid = cells,
                .textures = {faces, nil, nil},
                .arguments = {{.slot = 0U, .value = scheduling::bytes(standing)}, {.slot = 1U, .value = std::move(rows.bytes)}},
                .reached = std::move(rows.reached),
                .weight = static_cast<double>(rows.count)
            });
        };
        return fresh.lease().and_then([&](const std::shared_ptr<const Lease>& lease) {
            leases.push_back(lease);
            return bodies.rows(moment).and_then(walled).transform([&] { return Standing{.faces = faces, .lease = lease}; });
        });
    };
    const bool stays = !step.begins && !bodies.moving;
    return !stays && !bodies.held.empty() ? placed() : std::expected<Standing, scheduling::Failure>{stays ? before : Standing{}};
}

}

#pragma clang assume_nonnull end
