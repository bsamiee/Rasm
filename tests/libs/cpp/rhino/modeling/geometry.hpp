#pragma once

#include <catch2/catch_test_macros.hpp>
#include <opennurbs.h>

#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <functional>
#include <memory>
#include <ranges>
#include <utility>
#include <vector>

#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "testing/string_makers.hpp"

namespace test {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr rhino_cancellation cancelled{.context = nullptr, .requested = [](void*) static noexcept { return true; }};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto taking_geometry(std::vector<std::unique_ptr<ON_Geometry>>& output [[clang::lifetimebound]]) noexcept -> rhino_rows {
    return {.context = &output, .receive = [](void* context, const void*, std::size_t count, ON_Geometry** geometry) static {
                const auto slots = std::views::counted(geometry, static_cast<std::ptrdiff_t>(count));
                static_cast<std::vector<std::unique_ptr<ON_Geometry>>*>(context)->append_range(
                    slots | std::views::transform([](ON_Geometry*& slot) static { return std::unique_ptr<ON_Geometry>{std::exchange(slot, nullptr)}; }));
                return rhino_status_done;
            }};
}

template <typename Row, std::constructible_from<const Row&, std::unique_ptr<ON_Geometry>> Piece>
auto taking_pieces(std::vector<Piece>& output [[clang::lifetimebound]]) noexcept -> rhino_rows {
    return {.context = &output, .receive = [](void* context, const void* rows, std::size_t count, ON_Geometry** geometry) static {
                const auto extent = static_cast<std::ptrdiff_t>(count);
                auto& taken = *static_cast<std::vector<Piece>*>(context);
                const bool first = taken.empty();
                taken.append_range(std::views::zip_transform([](const Row& row, ON_Geometry*& slot) static { return Piece{row, std::unique_ptr<ON_Geometry>{std::exchange(slot, nullptr)}}; },
                    std::views::counted(static_cast<const Row*>(rows), extent),
                    std::views::counted(geometry, extent)));
                return first ? rhino_status_done : rhino_status_failed;
            }};
}

inline auto box_corners(const ON_BoundingBox& box) -> std::array<ON_3dPoint, 8> {
    return {box.Corner(0, 0, 0), box.Corner(1, 0, 0), box.Corner(1, 1, 0), box.Corner(0, 1, 0), box.Corner(0, 0, 1), box.Corner(1, 0, 1), box.Corner(1, 1, 1), box.Corner(0, 1, 1)};
}

template <typename Output = ON_Geometry*>
auto expect_geometry_refusal(rhino_status expected, std::invocable<Output&> auto create) -> void {
    ON_Point sentinel;
    Output output = &sentinel;
    const auto status = std::invoke(create, output);
    const std::unique_ptr<ON_Geometry> unexpected{output == &sentinel ? nullptr : static_cast<ON_Geometry*>(output)};
    CHECK(status == expected);
    CHECK(output == nullptr);
}

template <std::size_t... Corners>
    requires((Corners == 3U || Corners == 4U) && ...)
auto unwelded_mesh(const std::array<ON_3dPoint, Corners>&... faces) -> ON_Mesh {
    ON_Mesh mesh{static_cast<int>(sizeof...(faces)), static_cast<int>((0U + ... + Corners)), false, false};
    const auto append = [&mesh]<std::size_t Count>(const std::array<ON_3dPoint, Count>& face) {
        const int first = mesh.VertexCount();
        std::ranges::for_each(face, [&mesh](const ON_3dPoint& corner) { REQUIRE(mesh.SetVertex(mesh.VertexCount(), corner)); });
        REQUIRE(mesh.SetQuad(mesh.FaceCount(), first, first + 1, first + 2, first + static_cast<int>(Count) - 1));
    };
    (append(faces), ...);
    return mesh;
}

}
