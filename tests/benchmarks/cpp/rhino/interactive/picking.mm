#include <benchmark/state.h>
#include <benchmark/types.h>
#include <boost/scope/scope_exit.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <optional>
#include <ranges>
#include <utility>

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
    const auto row = part / grid_columns;
    return ON_3dPoint{grid_origin_x + grid_step_x * (part % grid_columns), grid_origin_y + grid_step_y * static_cast<double>(row), 0.0};
}

auto pick_target(std::uint32_t part) noexcept -> ON_3dPoint {
    const ON_3dPoint origin = part_origin(part);
    return (part % 4U) == 0U ? origin : origin + ON_3dVector{sector_outer, 0.0, 0.0};
}

auto perspective_view(CRhinoViewport& viewport) -> std::optional<rhino::interactive::scene::View> {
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
        return viewport.VP().IsValid() ? rhino::interactive::scene::view_of(pipeline) : std::nullopt;
    };
    return configured ? capture() : std::nullopt;
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto pick(benchmark::State& state) -> void {
    const auto count = static_cast<std::uint32_t>(state.range(0));
    Deterministic_lcg lcg{interactive_seed ^ count};
    auto fixture = display_list_of(count, 1U, lcg, [](std::uint32_t part) static { return part % 4U == 0U ? marker_of() : sector_of(sector_inner, sector_outer, 0.0, ON_PI); });
    std::ranges::for_each(std::views::indices(count), [&](std::uint32_t part) { fixture.parts[part].origin = scalar_point(part_origin(part)); });
    constexpr rhino::interactive::scene::Clock::time_point now{};
    with_scene_list(state, fixture, [&](rhino::interactive::scene::List& held) {
        CRhinoViewport viewport;
        const auto view = perspective_view(viewport);
        verify_oracle(state, view.has_value(), "could not configure perspective viewport for picking");
        std::ranges::for_each(view, [&](const rhino::interactive::scene::View& active) {
            const auto& evaluation = rhino::interactive::scene::prepare(held, active, now);
            verify_oracle(state, evaluation.placements.size() == count, "display-list preparation missed parts before picking");
            std::array<std::uint32_t, pick_queries> expected_parts{};
            std::ranges::generate(expected_parts, [&] { return static_cast<std::uint32_t>(lcg.next_index(count)); });
            std::array<ON_2dPoint, pick_queries> pointers{};
            std::ranges::transform(expected_parts, pointers.begin(), [&active](std::uint32_t target) { return ON_2dPoint{active.device * pick_target(target)}; });
            std::array<std::uint32_t, pick_queries> picked{};
            const rhino::interactive::scene::Selection selection{};
            const auto last = measure_batch(state, static_cast<benchmark::IterationCount>(expected_parts.size()), [&] {
                std::ranges::transform(pointers, picked.begin(), [&](const ON_2dPoint& pointer) {
                    return rhino::interactive::scene::pick(held, viewport, pointer, selection, now)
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
