#pragma once

#include <array>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "geometry/meshes/atlas.h"
#include "geometry/meshes/body.h"
#include "geometry/meshes/drainage.h"
#include "geometry/meshes/lines.h"
#include "geometry/meshes/scene.h"
#include "graphics/shading/primitives.h"

namespace test::meshes {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr auto none = std::numeric_limits<std::uint32_t>::max();
inline constexpr mesh_frame upright{.x = {.x = 1.0F}, .y = {.y = 1.0F}, .z = {.z = 1.0F}, .origin = {}};

// --- [TYPES] ---------------------------------------------------------------------------

struct Solid {
    std::vector<packed_float3> positions;
    std::vector<std::uint32_t> triangles;
    std::vector<packed_float3> normals;
    std::vector<packed_float2> coordinates;
    std::optional<mesh_frame> frame;

    auto body() const [[clang::lifetimebound]] -> mesh_body {
        return {
            .positions = positions.data(),
            .vertex_count = positions.size(),
            .triangles = triangles.data(),
            .triangle_count = triangles.size() / 3UZ,
            .normals = normals.empty() ? nullptr : normals.data(),
            .coordinates = coordinates.empty() ? nullptr : coordinates.data(),
            .slots = nullptr,
            .parts = nullptr,
            .frame = frame ? &*frame : nullptr
        };
    }

    auto operator+(const Solid& other) const -> Solid {
        Solid joined = *this;
        const auto first = static_cast<std::uint32_t>(positions.size());
        joined.positions.append_range(other.positions);
        joined.triangles.append_range(other.triangles | std::views::transform([first](std::uint32_t vertex) { return first + vertex; }));
        joined.normals.append_range(other.normals);
        joined.coordinates.append_range(other.coordinates);
        return joined;
    }
};

struct Release {
    static auto operator()(mesh_shape* _Nullable shape) noexcept -> void { mesh_shape_destroy(shape); }

    static auto operator()(mesh_scene* _Nullable scene) noexcept -> void { mesh_scene_destroy(scene); }

    static auto operator()(mesh_atlas* _Nullable atlas) noexcept -> void { mesh_atlas_destroy(atlas); }

    static auto operator()(mesh_lines* _Nullable lines) noexcept -> void { mesh_lines_destroy(lines); }

    static auto operator()(mesh_drainage* _Nullable drainage) noexcept -> void { mesh_drainage_destroy(drainage); }
};

struct Stage {
    std::vector<std::unique_ptr<mesh_shape, Release>> shapes;
    std::unique_ptr<mesh_scene, Release> scene;
};

struct Chart_sheet {
    std::unique_ptr<mesh_atlas, Release> atlas;
    float pitch;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SOLIDS]

inline auto box(packed_float3 low, packed_float3 high) -> Solid {
    const auto corner = [&](std::uint32_t index) {
        return packed_float3{.x = (index & 1U) != 0U ? high.x : low.x, .y = (index & 2U) != 0U ? high.y : low.y, .z = (index & 4U) != 0U ? high.z : low.z};
    };
    return {
        .positions = std::views::indices(8U) | std::views::transform(corner) | std::ranges::to<std::vector>(),
        .triangles = {0U, 2U, 3U, 0U, 3U, 1U, 4U, 5U, 7U, 4U, 7U, 6U, 0U, 1U, 5U, 0U, 5U, 4U, 2U, 6U, 7U, 2U, 7U, 3U, 0U, 4U, 6U, 0U, 6U, 2U, 1U, 3U, 7U, 1U, 7U, 5U},
        .normals = {},
        .coordinates = {},
        .frame = {}
    };
}

inline auto sheet(std::uint32_t columns, std::uint32_t rows, const std::function<packed_float3(float, float)>& place) -> Solid {
    const auto at = [&](std::uint32_t index) {
        const auto row = index / (columns + 1U);
        return packed_float2{static_cast<float>(index % (columns + 1U)) / static_cast<float>(columns), static_cast<float>(row) / static_cast<float>(rows)};
    };
    auto triangles = std::views::indices(columns * rows)
                     | std::views::transform([&](std::uint32_t cell) {
                           const auto first = cell / columns * (columns + 1U) + cell % columns;
                           const auto above = first + columns + 1U;
                           return std::array{first, first + 1U, above + 1U, first, above + 1U, above};
                       })
                     | std::views::join
                     | std::ranges::to<std::vector>();
    auto coordinates = triangles | std::views::transform(at) | std::ranges::to<std::vector>();
    return {
        .positions = std::views::indices((columns + 1U) * (rows + 1U)) | std::views::transform([&](std::uint32_t index) { return place(at(index).x, at(index).y); }) | std::ranges::to<std::vector>(),
        .triangles = std::move(triangles),
        .normals = {},
        .coordinates = std::move(coordinates),
        .frame = {}
    };
}

// --- [STAGES]

inline auto listed(const mesh_scene& scene, std::span<const mesh_site> sites) -> mesh_places {
    return {.scene = &scene, .sites = sites.data(), .count = sites.size(), .atlas = nullptr, .window = {}, .body = 0U, .detail = 0.0F};
}

inline auto charted(const mesh_atlas& atlas, const mesh_window& window, std::optional<const mesh_scene&> scene = {}, float detail = 0.0F) -> mesh_places {
    return {.scene = scene ? &*scene : nullptr, .sites = nullptr, .count = 0UZ, .atlas = &atlas, .window = window, .body = 0U, .detail = detail};
}

template <typename Held>
auto owned(mesh_status status, std::unique_ptr<Held, Release> made) -> std::expected<std::unique_ptr<Held, Release>, mesh_status> {
    return status == mesh_status_done ? std::expected<std::unique_ptr<Held, Release>, mesh_status>{std::move(made)} : std::unexpected{status};
}

inline auto staged(std::span<const Solid> solids, const mesh_frame& placed = upright) -> std::expected<Stage, mesh_status> {
    const auto bodies = solids | std::views::transform(&Solid::body) | std::ranges::to<std::vector>();
    std::vector<mesh_shape*> made(bodies.size());
    const auto status = mesh_shapes_create(bodies.data(), bodies.size(), nullptr, nullptr, nullptr, made.data());
    auto shapes = made | std::views::transform([](mesh_shape* shape) static { return std::unique_ptr<mesh_shape, Release>{shape}; }) | std::ranges::to<std::vector>();
    const auto place = [&] {
        const auto placements =
            shapes | std::views::transform([&](const auto& shape) { return mesh_placement{.shape = shape.get(), .frame = placed, .identity = 7U, .shelters = 0U}; }) | std::ranges::to<std::vector>();
        std::unique_ptr<mesh_scene, Release> scene;
        const auto opened = mesh_scene_create(placements.data(), placements.size(), nullptr, nullptr, nullptr, std::out_ptr(scene));
        return owned(opened, std::move(scene)).transform([&](std::unique_ptr<mesh_scene, Release> held) { return Stage{.shapes = std::move(shapes), .scene = std::move(held)}; });
    };
    return status == mesh_status_done ? place() : std::unexpected{status};
}

inline auto charted(const mesh_shape& shape, std::uint32_t width, std::uint32_t height, std::uint32_t reach = 0U) -> std::expected<Chart_sheet, mesh_status> {
    const mesh_raster raster{.slot = none, .corner = {}, .width = width, .height = height, .reach = reach};
    float pitch{};
    std::unique_ptr<mesh_atlas, Release> made;
    const auto status = mesh_atlas_create(&shape, &raster, nullptr, nullptr, &pitch, std::out_ptr(made));
    return owned(status, std::move(made)).transform([&](std::unique_ptr<mesh_atlas, Release> atlas) { return Chart_sheet{.atlas = std::move(atlas), .pitch = pitch}; });
}

}
