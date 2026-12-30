#pragma once

#include <catch2/catch_test_macros.hpp>
#include <opennurbs.h>

#include <algorithm>
#include <concepts>
#include <cstddef>
#include <functional>
#include <memory>
#include <ranges>
#include <utility>
#include <vector>

#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "testing/string_makers.hxx"

namespace test {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto sheet(const ON_Plane& plane = ON_Plane::World_xy, const ON_Interval& u = ON_Interval{0.0, 4.0}, const ON_Interval& v = ON_Interval{0.0, 10.0}) -> ON_PlaneSurface {
    ON_PlaneSurface surface{plane};
    REQUIRE(surface.SetExtents(0, u, true));
    REQUIRE(surface.SetExtents(1, v, true));
    return surface;
}

template <typename Row, typename Receiver>
auto taking_geometry(Receiver& output [[clang::lifetimebound]]) noexcept -> rhino_rows {
    return {.context = &output, .receive = [](void* context, const void* rows, std::size_t count, ON_Geometry** geometry) static {
                const auto length = static_cast<std::ptrdiff_t>(count);
                const auto pieces = std::views::zip(std::views::counted(static_cast<const Row*>(rows), length), std::views::counted(geometry, length));
                std::ranges::for_each(pieces, [context](auto&& piece) {
                    auto& [row, slot] = piece;
                    static_cast<Receiver*>(context)->take(row, std::unique_ptr<ON_Geometry>{std::exchange(slot, nullptr)});
                });
                return rhino_status_done;
            }};
}

inline auto taking_geometry(std::vector<std::unique_ptr<ON_Geometry>>& output [[clang::lifetimebound]]) noexcept -> rhino_rows {
    return {.context = &output, .receive = [](void* context, const void*, std::size_t count, ON_Geometry** geometry) static {
                const auto slots = std::views::counted(geometry, static_cast<std::ptrdiff_t>(count));
                auto& taken = *static_cast<std::vector<std::unique_ptr<ON_Geometry>>*>(context);
                taken.reserve(taken.size() + count);
                std::ranges::for_each(slots, [&taken](ON_Geometry*& slot) { taken.emplace_back(std::exchange(slot, nullptr)); });
                return rhino_status_done;
            }};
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
