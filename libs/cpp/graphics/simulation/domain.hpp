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

struct Enclosure {
    id<MTLTexture> _Nullable faces{};
    id<MTLTexture> _Nullable walls{};
    id<MTLTexture> _Nullable skins{};
};

struct Standing {
    Enclosure enclosure{};
    std::shared_ptr<const Lease> lease{};
};

enum class Skins : std::uint8_t { none, resisting, warming };

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GRIDS]

constexpr auto along(MTLSize cells, std::size_t axis) -> std::size_t { return std::array{cells.width, cells.height, cells.depth}[axis]; }

constexpr auto each_axis(MTLSize cells, auto change) -> MTLSize { return {change(cells.width), change(cells.height), change(cells.depth)}; }

inline auto extent(id<MTLTexture> _Nullable texture) -> MTLSize { return {.width = texture.width, .height = texture.height, .depth = texture.depth}; }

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
    constexpr auto most = static_cast<float>(simulation_most_side + 1);
    const auto halving = [](std::size_t count) static {
        constexpr auto odd_parts = 3U * 5U;
        const auto odd = count >> static_cast<std::size_t>(std::countr_zero(count));
        return count == 1U || (count % 2U == 0U && odd < odd_parts && odd_parts % odd == 0U);
    };
    const auto wanted = [&](float length) {
        const auto count = static_cast<std::size_t>(std::clamp(std::round(length / cell), 1.0F, most));
        return *std::ranges::find_if(std::views::iota(count, 2U * count + 1U), halving);
    };
    const auto [x, y, z] = dimensions(domain);
    return {.width = wanted(x), .height = wanted(y), .depth = wanted(z)};
}

constexpr auto count_of(MTLSize cells) -> std::size_t { return cells.width * cells.height * cells.depth; }

constexpr auto longest_of(MTLSize cells) -> std::size_t { return std::max({cells.width, cells.height, cells.depth}); }

// --- [MEMORY]

constexpr auto volume(MTLPixelFormat format, MTLSize cells) -> scheduling::Shape { return {.format = format, .extent = cells, .type = MTLTextureType3D}; }

inline auto allocatable(MTLSize cells) -> std::expected<MTLSize, scheduling::Failure> {
    return scheduling::valid({{.holds = longest_of(cells) <= simulation_most_side, .reason = std::format("a grid takes at most {} cells along an axis", +simulation_most_side)}}).transform([&] {
        return cells;
    });
}

// --- [FIELDS]

inline auto field_of(id<MTLTexture> texture, const simulation_domain& domain, std::uint32_t slot, double time) -> field_picture {
    const auto beyond = [&](std::size_t axis) {
        const auto lower = std::span{domain.lower}[axis];
        const bool held = along(extent(texture), axis) == 1U || (lower == simulation_side_closed && std::span{domain.upper}[axis] == simulation_side_closed);
        return lower == simulation_side_periodic ? metal_wrap_mode_code_periodic : held ? metal_wrap_mode_code_clamp : metal_wrap_mode_code_black;
    };
    return {
        .picture = {.texture = (__bridge void*)texture, .content = field_picture_content_data, .form = field_picture_form_volume, .slot = slot},
        .place = {.basis = field_basis_site, .origin = domain.origin},
        .extent = domain.size,
        .sides = {beyond(0U), beyond(1U), beyond(2U)},
        .unit = parameter_unit_one,
        .scale = 1.0F,
        .lanes = 1U,
        .time = static_cast<float>(time)
    };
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

inline auto follows_field(bool followed) -> scheduling::Constant { return {.index = simulation_constant_followed, .value = followed ? 1U : 0U}; }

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

    auto rows(Field_moment moment) const -> std::expected<Bound_rows, scheduling::Failure> { return followed(Rows{}, *follows, list, std::span{held}, moment).transform(bound); }
};

// --- [PASSES]

inline auto cleared(id<MTLTexture> _Nullable cells) -> scheduling::Pass { return {.kernel = {.name = "simulation_clear"}, .grid = extent(cells), .textures = {cells}}; }

inline auto walled(const simulation_domain& domain, const Bodies& bodies, const Enclosure& enclosure, Field_moment moment) -> std::expected<scheduling::Pass, scheduling::Failure> {
    return bodies.rows(moment).transform([&](Bound_rows rows) {
        const simulation_standing standing{.domain = domain, .bodies = rows.count, .time = static_cast<float>(moment.time), .interval = static_cast<float>(moment.interval)};
        return scheduling::Pass{
            .kernel = {.name = "simulation_walls", .constants = {follows_field(rows.follows)}},
            .grid = extent(enclosure.faces),
            .textures = {enclosure.faces, enclosure.walls, enclosure.skins},
            .arguments = {{.slot = 0U, .value = scheduling::bytes(standing)}, {.slot = 1U, .value = std::move(rows.bytes)}},
            .reached = std::move(rows.reached),
            .weight = static_cast<double>(rows.count)
        };
    });
}

inline auto stood(Step& step, const simulation_domain& domain, const Bodies& bodies, MTLSize cells, Skins skins, const Standing& before, std::vector<std::shared_ptr<const Lease>>& leases)
    -> std::expected<Standing, scheduling::Failure> {
    const auto placed = [&] {
        Fresh fresh{step.pool};
        const auto image = [&](bool wanted) { return wanted ? fresh.image(volume(MTLPixelFormatRGBA16Float, cells)) : nil; };
        const Enclosure enclosure{.faces = image(true), .walls = image(skins != Skins::none), .skins = image(skins == Skins::warming)};
        return fresh.lease().and_then([&](const std::shared_ptr<const Lease>& lease) {
            leases.push_back(lease);
            return walled(domain, bodies, enclosure, {.time = step.moment.start(), .interval = step.moment.interval})
                .and_then([&](const scheduling::Pass& pass) { return step.schedule.run(pass); })
                .transform([&] { return Standing{.enclosure = enclosure, .lease = lease}; });
        });
    };
    const bool stays = !step.begins && !bodies.moving;
    return !stays && !bodies.held.empty() ? placed() : std::expected<Standing, scheduling::Failure>{stays ? before : Standing{}};
}

}

#pragma clang assume_nonnull end
