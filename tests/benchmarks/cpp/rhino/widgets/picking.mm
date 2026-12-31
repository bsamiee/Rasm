#include "rhino/widgets/primitives/picking.hxx"

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <optional>
#include <random>
#include <ranges>
#include <utility>

#include <benchmark/state.h>
#include <benchmark/types.h>
#include <boost/scope/scope_exit.hpp>

#include "bench/results.hxx"
#include "bench/runner.hxx"
#include "rhino/identities.h"
#include "rhino/widgets/drawing/styles.hxx"
#include "rhino/widgets/drawing/views.hxx"
#include "rhino/widgets/lists/display_lists.h"
#include "rhino/widgets/lists/display_lists.hxx"
#include "rhino/widgets/lists/evaluations.hxx"
#include "rhino_host/evaluated_list.hxx"

#include "scene.hxx"

namespace bench::widgets {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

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

// --- [FIXTURES] ------------------------------------------------------------------------

auto part_origin(std::uint32_t part) noexcept -> ON_3dPoint {
    const auto row = part / grid_columns;
    return ON_3dPoint{grid_origin_x + grid_step_x * (part % grid_columns), grid_origin_y + grid_step_y * static_cast<double>(row), 0.0};
}

auto pick_target(std::uint32_t part) noexcept -> ON_3dPoint {
    const ON_3dPoint origin = part_origin(part);
    return (part % 4U) == 0U ? origin : origin + ON_3dVector{sector_outer, 0.0, 0.0};
}

auto perspective_view(CRhinoViewport& viewport) -> std::optional<rhino::widgets::View> {
    ON_Viewport projected;
    const bool configured = projected.SetProjection(ON::perspective_view) && projected.SetCameraLocation(ON_3dPoint{0.0, 0.0, 120.0}) && projected.SetCameraDirection(-ON_3dVector::ZAxis)
                            && projected.SetCameraUp(ON_3dVector::YAxis) && projected.SetFrustum(-1.6, 1.6, -0.9, 0.9, 1.0, 400.0)
                            && projected.SetScreenPort(0, viewport_width, viewport_height, 0, 0, 1) && viewport.SetVP(projected, BOOL32{false}, BOOL32{false});
    const auto capture = [&] {
        viewport.SetScreenSize(viewport_width, viewport_height, true);
        CDisplayPipelineAttributes attributes;
        attributes.m_nPointSize = 1;
        CRhinoDisplayPipeline pipeline{viewport};
        pipeline.VP() = viewport.VP();
        pipeline.SetDpiScale(1.0F);
        auto* const prior = std::exchange(pipeline.m_pDisplayAttrs, &attributes);
        const auto restore = boost::scope::make_scope_exit([&] noexcept { pipeline.m_pDisplayAttrs = prior; });
        return viewport.VP().IsValid() ? rhino::widgets::view_of(pipeline) : std::nullopt;
    };
    return configured ? capture() : std::nullopt;
}

}

// --- [BENCHMARKS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto pick(benchmark::State& state) -> void {
    const auto count = static_cast<std::uint32_t>(state.range(0));
    std::mt19937 engine{widget_seed ^ count};
    auto fixture =
        display_list_of(count, 1U, engine, [](std::uint32_t part) static { return part % 4U == 0U ? test::Placed_primitive::point_at() : sector_of(sector_inner, sector_outer, 0.0, ON_PI); });
    std::ranges::for_each(std::views::indices(count), [&](std::uint32_t part) { fixture.parts[part].origin = test::Placed_primitive::place(part_origin(part)); });
    constexpr rhino::widgets::Clock::time_point now{};
    with_scene_list(state, fixture, [&](rhino::widgets::List& held) {
        CRhinoViewport viewport;
        const auto view = perspective_view(viewport);
        verify(state, view.has_value(), "could not configure perspective viewport for picking");
        std::ranges::for_each(view, [&](const rhino::widgets::View& active) {
            const auto& evaluation = rhino::widgets::prepare(held, active, now);
            verify(state, evaluation.placements.size() == count, "display-list preparation missed parts before picking");
            std::array<std::uint32_t, pick_queries> expected_parts{};
            std::ranges::generate(expected_parts, [&] { return std::uniform_int_distribution<std::uint32_t>{0U, count - 1U}(engine); });
            std::array<ON_2dPoint, pick_queries> pointers{};
            std::ranges::transform(expected_parts, pointers.begin(), [&active](std::uint32_t target) { return ON_2dPoint{active.device * pick_target(target)}; });
            std::array<std::uint32_t, pick_queries> picked{};
            const rhino::widgets::Selection selection{};
            const auto last = measure_batch(state, static_cast<benchmark::IterationCount>(expected_parts.size()), [&] {
                std::ranges::transform(pointers, picked.begin(), [&](const ON_2dPoint& pointer) {
                    return rhino::widgets::pick(held, viewport, pointer, selection, now).transform([](const rhino::widgets::Hit& hit) static noexcept { return hit.part; }).value_or(no_part);
                });
                return picked.back();
            });
            verify(state, last == expected_parts.back(), "projected pick missed or misidentified a part");
            verify(state, digest(expected_parts), digest(picked));
        });
    });
}

}
