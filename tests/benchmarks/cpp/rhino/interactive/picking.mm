#include <benchmark/state.h>
#include <benchmark/types.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <optional>
#include <ranges>
#include <vector>

#include "bench/deterministic_lcg.hpp"
#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/identities.h"
#include "scene.hpp"

namespace bench::interactive {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::size_t pick_queries = 64UZ;
constexpr std::uint32_t grid_columns = 32U;
constexpr double grid_origin_x = -160.0;
constexpr double grid_origin_y = -90.0;
constexpr double grid_step_x = 10.32;
constexpr double grid_step_y = 5.80;
constexpr double sector_inner = 0.35;
constexpr double sector_outer = 0.70;
constexpr int viewport_width = 1920;
constexpr int viewport_height = 1080;
constexpr std::uint32_t no_part = std::numeric_limits<std::uint32_t>::max();

// --- [OPERATIONS] ----------------------------------------------------------------------

auto part_origin(std::uint32_t part) noexcept -> ON_3dPoint {
    return ON_3dPoint{grid_origin_x + (grid_step_x * static_cast<double>(part % grid_columns)), grid_origin_y + (grid_step_y * std::floor(static_cast<double>(part) / grid_columns)), 0.0};
}

auto pick_target(std::uint32_t part) noexcept -> ON_3dPoint {
    const ON_3dPoint origin = part_origin(part);
    return (part % 4U) == 0U ? origin : origin + ON_3dVector{sector_outer, 0.0, 0.0};
}

auto perspective_view(CRhinoViewport& viewport [[clang::lifetimebound]]) -> std::optional<rhino::interactive::scene::View> {
    ON_Viewport projected;
    ON_Xform camera;
    ON_Xform device;
    ON_Xform local;
    ON_4iRect port{};
    const bool configured = projected.SetProjection(ON::perspective_view) && projected.SetCameraLocation(ON_3dPoint{0.0, 0.0, 120.0}) && projected.SetCameraDirection(ON_3dVector{0.0, 0.0, -1.0})
                            && projected.SetCameraUp(ON_3dVector::YAxis) && projected.SetFrustum(-1.6, 1.6, -0.9, 0.9, 1.0, 400.0)
                            && projected.SetScreenPort(0, viewport_width, viewport_height, 0, 0, 1) && viewport.SetVP(projected, BOOL32{0}, BOOL32{0});
    viewport.SetScreenSize(viewport_width, viewport_height, true);
    const bool matrices = configured && viewport.VP().IsValid() && viewport.VP().GetXform(ON::world_cs, ON::camera_cs, camera) && viewport.VP().GetXform(ON::world_cs, ON::screen_cs, device)
                          && viewport.VP().GetXform(ON::screen_cs, ON::world_cs, local) && viewport.VP().GetScreenPort(&port.left, &port.right, &port.bottom, &port.top);
    const auto make_view = [&] {
        const auto rows = std::bit_cast<std::array<std::array<double, 4>, 4>>(device.m_xform);
        return rhino::interactive::scene::View{
            .viewport = viewport.VP(),
            .document = std::nullopt,
            .projection = {.camera = camera, .device = {rows[0], rows[1], rows[3]}, .clip = viewport.VP().ClipModXform()},
            .device = device,
            .local = local,
            .port = port,
            .dpi = 1.0,
            .point_size = 1.0,
            .serial = viewport.RuntimeSerialNumber(),
            .dark = false
        };
    };
    return matrices ? std::optional{make_view()} : std::nullopt;
}

auto pick_fixture_of(std::uint32_t count, Deterministic_lcg& lcg) -> Display_list {
    auto fixture = display_list_of(
        count,
        1U,
        lcg,
        [](std::uint32_t) static { return std::vector<rhino_operation>{}; },
        [](std::uint32_t part) static { return (part % 4U) == 0U ? marker_of() : sector_of(sector_inner, sector_outer, 0.0, ON_PI); });
    std::ranges::for_each(std::views::indices(count), [&](std::uint32_t part) {
        const ON_3dPoint origin = part_origin(part);
        fixture.parts[part].origin = {.x = scalar(origin.x), .y = scalar(origin.y), .z = scalar(origin.z)};
    });
    return fixture;
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto pick(benchmark::State& state) -> void {
    const auto count = static_cast<std::uint32_t>(state.range(0));
    Deterministic_lcg lcg{interactive_seed ^ count};
    const auto fixture = pick_fixture_of(count, lcg);
    with_list(state, fixture, [&](rhino_session&, rhino_handle, rhino::interactive::scene::List& held) {
        CRhinoViewport viewport;
        const auto view = perspective_view(viewport);
        verify_oracle(state, view.has_value(), "could not configure perspective viewport for picking");
        std::ranges::for_each(view, [&](const rhino::interactive::scene::View& active) {
            const auto& evaluation = rhino::interactive::scene::prepare(held, active, rhino::interactive::scene::Clock::time_point{});
            verify_oracle(state, evaluation.placements.size() == count, "display-list preparation missed parts before picking");
            const auto expected_parts =
                std::views::indices(pick_queries) | std::views::transform([&](std::size_t) { return static_cast<std::uint32_t>(lcg.next_index(count)); }) | std::ranges::to<std::vector>();
            const auto pointers = expected_parts | std::views::transform([&active](std::uint32_t target) { return ON_2dPoint{active.device * pick_target(target)}; }) | std::ranges::to<std::vector>();
            std::vector<std::uint32_t> picked(pick_queries);
            const rhino::interactive::scene::Selection selection{};
            const auto last = measure_batch(state, static_cast<benchmark::IterationCount>(pick_queries), [&] {
                std::ranges::transform(pointers, picked.begin(), [&](const ON_2dPoint& pointer) {
                    return rhino::interactive::scene::pick(held, viewport, pointer, selection, rhino::interactive::scene::Clock::time_point{})
                        .transform([](const rhino::interactive::scene::Hit& hit) static noexcept { return hit.part; })
                        .value_or(no_part);
                });
                return picked.back();
            });
            verify_oracle(state, last == expected_parts.back(), "projected pick missed or misidentified a part");
            verify_oracle(state, digest(expected_parts), digest(picked));
            processed(state, count, count * sizeof(rhino_part));
        });
    });
}

}
