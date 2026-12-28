#pragma once

#include <catch2/catch_test_macros.hpp>
#include <opennurbs.h>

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

inline auto box_corners(const ON_BoundingBox& box) -> std::array<ON_3dPoint, 8> {
    return {box.Corner(0, 0, 0), box.Corner(1, 0, 0), box.Corner(1, 1, 0), box.Corner(0, 1, 0), box.Corner(0, 0, 1), box.Corner(1, 0, 1), box.Corner(1, 1, 1), box.Corner(0, 1, 1)};
}

auto expect_geometry_refusal(rhino_status expected, std::invocable<ON_Geometry*&> auto create) -> void {
    ON_Point sentinel;
    ON_Geometry* output = &sentinel;
    const auto status = std::invoke(create, output);
    const std::unique_ptr<ON_Geometry> unexpected{output == &sentinel ? nullptr : output};
    CHECK(status == expected);
    CHECK(output == nullptr);
}

}
